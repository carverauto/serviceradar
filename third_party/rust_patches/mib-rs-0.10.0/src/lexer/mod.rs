//! SMI/MIB lexer (tokenizer).
//!
//! Converts raw source bytes into a stream of [`Token`]s. Handles
//! SMIv1/SMIv2 syntax including `--` comments, hex/binary string literals,
//! MACRO body skipping, and EXPORTS body skipping. A separate lossless mode
//! retains whitespace, comments, skipped bodies, and recovery text.

pub mod token;

pub use crate::syntax::{SyntaxKind, is_forbidden_keyword, lookup_keyword};
pub use token::Token;

use crate::source::{SourceDocument, SourceRange};
use crate::types::{DiagCode, Diagnostic, DiagnosticConfig};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum LexerState {
    Normal,
    InMacro,
    InExports,
    InComment,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum LexerMode {
    Semantic,
    Lossless,
}

fn is_identifier_body_byte(byte: u8) -> bool {
    byte.is_ascii_alphanumeric() || matches!(byte, b'_' | b'-')
}

/// The character at a place and its length. A byte that is no UTF-8 is one of Latin-1.
fn char_at(source: &[u8], at: usize) -> Option<(char, usize)> {
    let byte = *source.get(at)?;
    if byte.is_ascii() {
        return Some((char::from(byte), 1));
    }
    let end = source.len().min(at + 4);
    let text = source[at..end].utf8_chunks().next()?.valid();
    let first = text.chars().next();
    Some(first.map_or((char::from(byte), 1), |c| (c, c.len_utf8())))
}

/// Whether a mark stands at `at` that hides text: the start of a comment in another language,
/// a dash that stands for `--`, a drawn line, or the `&` of a page foot.
fn is_foreign_mark(source: &[u8], at: usize) -> bool {
    matches!(
        &source[at..],
        [b'#' | b'%' | b'!' | b'&' | b'*', ..]
            | [b'/', b'/' | b'*', ..]
            | [b'=', b'=', ..]
            | [b'~', b'~', ..]
            | [b'+', b'+', ..]
    ) || matches!(
        char_at(source, at),
        Some(('\u{96}' | '\u{97}' | '\u{2013}' | '\u{2014}', _))
    )
}

/// Where the text ends that a mark at `at` hides, or `None` without such a mark. It hides the
/// rest of its line, or the text to the end of a comment such as `/* x */` in it.
pub(crate) fn foreign_comment_end(source: &[u8], at: usize) -> Option<usize> {
    let rest = source.get(at..)?;
    if !is_foreign_mark(source, at) {
        return None;
    }
    let is_end = |b: &u8| matches!(b, b'\n' | b'\r');
    let line = &rest[..rest.iter().position(is_end).unwrap_or(rest.len())];
    let close = line
        .strip_prefix(b"/*")
        .and_then(|body| body.windows(2).position(|pair| pair == b"*/"));
    Some(at + close.map_or(line.len(), |body| body + 4))
}

/// Where the hex or binary string ends that starts at `at`, or `None` without one. The lexer
/// reads one over several lines only when it has nothing but hex digits.
pub(crate) fn literal_end(source: &[u8], at: usize) -> Option<usize> {
    let body = source.get(at..)?.strip_prefix(b"'")?;
    let mut is_text = false;
    let mut has_lines = false;
    let close = body.iter().position(|byte| {
        has_lines |= matches!(byte, b'\n' | b'\r');
        is_text |=
            !byte.is_ascii_hexdigit() && !matches!(byte, b' ' | b'\t' | b'\n' | b'\r' | b'\'');
        *byte == b'\'' || (is_text && has_lines)
    })?;
    let suffix = body[close..].strip_prefix(b"'")?.first()?;
    matches!(suffix, b'H' | b'h' | b'B' | b'b').then_some(at + close + 3)
}

/// Whether a character shows nothing. Editors leave such marks in a file.
fn is_invisible(c: char) -> bool {
    let shows_nothing = c.is_ascii_control()
        || matches!(
            c,
            '\u{ad}' | '\u{200b}'..='\u{200f}' | '\u{2060}' | '\u{feff}'
        );
    shows_nothing && !c.is_whitespace()
}

/// Whether a character belongs to no token.
fn is_unexpected(c: char) -> bool {
    let byte = u8::try_from(c).ok().filter(u8::is_ascii);
    let in_token = |byte| {
        matches!(byte, b'"' | b'\'')
            || (is_identifier_body_byte(byte) && byte != b'_')
            || SyntaxKind::from_punctuation_byte(byte).is_some()
    };
    !byte.is_some_and(in_token) && !c.is_whitespace() && !is_invisible(c)
}

/// Whether one of these places, in the order of the text, is in a part of it.
fn any_in(places: &[usize], range: std::ops::Range<usize>) -> bool {
    let first = places.partition_point(|at| *at < range.start);
    places.get(first).is_some_and(|at| *at < range.end)
}

/// Whether a token in the braces after a name shows that they are not the OID of a module.
/// The lexer would skip the body of a MACRO or EXPORTS there.
pub(crate) fn ends_module_oid(kind: SyntaxKind) -> bool {
    matches!(
        kind,
        SyntaxKind::LBrace | SyntaxKind::EofToken | SyntaxKind::KwMacro | SyntaxKind::KwExports
    )
}

/// Whether a definition starts with three tokens of these kinds, told by its first clause.
/// The names in an EXPORTS or IMPORTS list, also those of macros, do not look like that.
pub(crate) fn starts_definition(first: SyntaxKind, second: SyntaxKind, third: SyntaxKind) -> bool {
    match second {
        SyntaxKind::ColonColonEqual => first.is_identifier() || first.is_type_keyword(),
        SyntaxKind::KwMacro => first.is_identifier() || first.is_macro_keyword(),
        SyntaxKind::KwObject => first.is_name() && third == SyntaxKind::KwIdentifier,
        _ => first.is_name() && second.is_macro_keyword() && third.is_clause_keyword(),
    }
}

/// Tokenizer for SMIv1/SMIv2 MIB source text.
///
/// Operates on raw bytes and produces [`Token`]s. The lexer tracks internal
/// state to skip MACRO bodies and EXPORTS clauses, which are not needed
/// by the parser.
///
/// Can be used as an [`Iterator`] (yields tokens until EOF) or consumed
/// all at once via [`tokenize`](Lexer::tokenize).
pub struct Lexer<'src, 'cfg> {
    document: &'src SourceDocument,
    source: &'src [u8],
    pos: usize,
    state: LexerState,
    mode: LexerMode,
    comment_start: usize,
    /// Whether this lexer only looks ahead for another one.
    is_fork: bool,
    /// Where unexpected characters were skipped, in the order of the text.
    skipped: Vec<usize>,
    /// Where marks hid the rest of their line, in the order of the text.
    hidden: Vec<usize>,
    diagnostics: Vec<Diagnostic>,
    diag_config: &'cfg DiagnosticConfig,
}

impl<'src, 'cfg> Lexer<'src, 'cfg> {
    /// A lexer that continues from here without the diagnostics so far, for looking ahead.
    pub(crate) fn fork(&self) -> Self {
        Self {
            document: self.document,
            source: self.source,
            pos: self.pos,
            state: self.state,
            mode: self.mode,
            comment_start: self.comment_start,
            is_fork: true,
            skipped: Vec::new(),
            hidden: Vec::new(),
            diagnostics: Vec::new(),
            diag_config: self.diag_config,
        }
    }

    /// Create a new lexer over a retained source document.
    pub fn new(document: &'src SourceDocument, diag_config: &'cfg DiagnosticConfig) -> Self {
        Self::with_mode(document, diag_config, LexerMode::Semantic)
    }

    /// Create a lexer that retains every source byte in its token stream.
    ///
    /// In addition to semantic tokens, this mode emits whitespace and comments
    /// as trivia tokens, skipped `MACRO` and `EXPORTS` bodies as opaque text,
    /// and lexer recovery regions as error tokens.
    pub fn new_lossless(
        document: &'src SourceDocument,
        diag_config: &'cfg DiagnosticConfig,
    ) -> Self {
        Self::with_mode(document, diag_config, LexerMode::Lossless)
    }

    fn with_mode(
        document: &'src SourceDocument,
        diag_config: &'cfg DiagnosticConfig,
        mode: LexerMode,
    ) -> Self {
        Lexer {
            document,
            source: document.bytes(),
            pos: 0,
            state: LexerState::Normal,
            mode,
            comment_start: 0,
            is_fork: false,
            skipped: Vec::new(),
            hidden: Vec::new(),
            diagnostics: Vec::new(),
            diag_config,
        }
    }

    /// Consume all source text and return the token stream and diagnostics.
    /// The token stream always ends with `SyntaxKind::EofToken`.
    pub fn tokenize(mut self) -> (Vec<Token>, Vec<Diagnostic>) {
        let estimated = (self.source.len() / 6).max(64);
        let mut tokens: Vec<Token> = Vec::with_capacity(estimated);
        tokens.extend(&mut self);
        // Always terminate with EOF
        tokens.push(Token {
            kind: SyntaxKind::EofToken,
            span: self.span_from(self.pos),
        });
        (tokens, self.diagnostics)
    }

    /// Advance the lexer and return the next token.
    ///
    /// Returns [`SyntaxKind::EofToken`] when the input is exhausted. Unlike the
    /// [`Iterator`] impl, this always returns a token (never `None`).
    pub fn next_token(&mut self) -> Token {
        loop {
            match self.state {
                LexerState::InComment => return self.emit_comment(),
                LexerState::InMacro => {
                    if let Some(tok) = self.skip_macro_body() {
                        return tok;
                    }
                }
                LexerState::InExports => {
                    if let Some(tok) = self.skip_exports_body() {
                        return tok;
                    }
                }
                LexerState::Normal => {
                    if let Some(tok) = self.next_normal_token() {
                        return tok;
                    }
                }
            }
        }
    }

    // -- Internal helpers --

    fn is_eof(&self) -> bool {
        self.pos >= self.source.len()
    }

    fn peek(&self) -> Option<u8> {
        self.source.get(self.pos).copied()
    }

    fn peek_at(&self, offset: usize) -> Option<u8> {
        self.source.get(self.pos + offset).copied()
    }

    fn advance(&mut self) -> Option<u8> {
        let b = self.source.get(self.pos).copied()?;
        self.pos += 1;
        Some(b)
    }

    fn char_at(&self, at: usize) -> Option<(char, usize)> {
        char_at(self.source, at)
    }

    /// The bytes of the blank at a place, or 0. Every white space of Unicode is one, and so
    /// is a mark that shows nothing, such as a byte order mark or Ctrl-Z.
    fn blank_len(&self, at: usize) -> usize {
        match self.char_at(at) {
            Some((c, len)) if c.is_whitespace() || is_invisible(c) => len,
            _ => 0,
        }
    }

    /// Where the blanks at a place end, on the same line.
    fn after_blanks(&self, mut at: usize) -> usize {
        while !matches!(self.source.get(at), Some(b'\n' | b'\r')) && self.blank_len(at) > 0 {
            at += self.blank_len(at);
        }
        at
    }

    fn skip_whitespace(&mut self) {
        while self.blank_len(self.pos) > 0 {
            self.pos += self.blank_len(self.pos);
        }
    }

    fn scan_whitespace(&mut self) -> Token {
        let start = self.pos;
        self.skip_whitespace();
        self.token(SyntaxKind::Whitespace, start)
    }

    fn skip_line_ending(&mut self) {
        if let Some(b) = self.advance()
            && b == b'\r'
            && self.peek() == Some(b'\n')
        {
            self.advance();
        }
    }

    fn span_from(&self, start: usize) -> SourceRange {
        self.document
            .range(start..self.pos)
            .expect("lexer positions remain within the source document")
    }

    fn token(&self, kind: SyntaxKind, start: usize) -> Token {
        Token {
            kind,
            span: self.span_from(start),
        }
    }

    fn remaining(&self) -> &[u8] {
        &self.source[self.pos..]
    }

    fn is_comment_start(&self) -> bool {
        self.remaining().starts_with(b"--")
    }

    fn emit_diagnostic(&mut self, code: DiagCode, span: SourceRange, message: impl Into<String>) {
        if !self.diag_config.should_collect(code) {
            return;
        }
        let severity = self.diag_config.effective_severity(code);
        self.diagnostics.push(Diagnostic {
            code,
            severity,
            message: message.into(),
            module: None,
            range: Some(span),
        });
    }

    // -- Normal state scanning --

    /// Returns None to signal retry (skipped junk or entered comment state).
    fn next_normal_token(&mut self) -> Option<Token> {
        if self.mode == LexerMode::Lossless && self.blank_len(self.pos) > 0 {
            return Some(self.scan_whitespace());
        }
        self.skip_whitespace();

        let start = self.pos;

        let b = match self.peek() {
            None => return Some(self.token(SyntaxKind::EofToken, start)),
            Some(b) => b,
        };

        // Comment start: --
        if self.is_comment_start() {
            self.comment_start = start;
            self.pos += 2;
            self.state = LexerState::InComment;
            return None;
        }

        // Dot or DotDot
        if b == b'.' {
            self.advance();
            if self.peek() == Some(b'.') {
                self.advance();
                return Some(self.token(SyntaxKind::DotDot, start));
            }
            return Some(self.token(SyntaxKind::Dot, start));
        }

        // Colon or ColonColonEqual
        if b == b':' {
            self.pos += 1;
            if self.remaining().starts_with(b":=") {
                self.pos += 2;
                return Some(self.token(SyntaxKind::ColonColonEqual, start));
            }
            return Some(self.token(SyntaxKind::Colon, start));
        }

        // Minus or NegativeNumber
        if b == b'-' {
            if let Some(next) = self.peek_at(1)
                && next.is_ascii_digit()
            {
                return Some(self.scan_negative_number());
            }
            self.advance();
            return Some(self.token(SyntaxKind::Minus, start));
        }

        // Remaining single-character punctuation
        if let Some(kind) = SyntaxKind::from_punctuation_byte(b) {
            self.advance();
            return Some(self.token(kind, start));
        }

        // Number
        if b.is_ascii_digit() {
            return Some(self.scan_number());
        }

        // Quoted string
        if b == b'"' {
            return Some(self.scan_quoted_string());
        }

        // Hex or binary string
        if b == b'\'' {
            return Some(self.scan_hex_or_bin_string());
        }

        // Identifier or keyword
        if b.is_ascii_alphabetic() {
            return Some(self.scan_identifier_or_keyword());
        }

        if self.at_foreign_comment() {
            self.hidden.push(start);
            self.skip_foreign_comment();
            let token = self.unexpected_token(start, start);
            return (self.mode == LexerMode::Lossless).then_some(token);
        }

        // Unexpected character
        let is_word = self.skip_unexpected() || self.at_definition_keyword();
        let token = self.unexpected_token(start, start);
        if !is_word {
            self.skipped.push(start);
        }
        (is_word || self.mode == LexerMode::Lossless).then_some(token)
    }

    fn at_foreign_comment(&self) -> bool {
        foreign_comment_end(self.source, self.pos).is_some()
    }

    fn at_slash_comment(&self) -> bool {
        matches!(self.remaining(), [b'/', b'/' | b'*', ..])
    }

    fn skip_foreign_comment(&mut self) {
        self.pos = foreign_comment_end(self.source, self.pos).unwrap_or(self.pos);
    }

    /// Whether a character starts here that belongs to no token.
    fn at_unexpected(&self) -> bool {
        self.char_at(self.pos)
            .is_some_and(|(c, _)| is_unexpected(c))
    }

    /// Skips an unexpected character and the rest of the word that it is in. Tells whether it
    /// is in a word, or is a letter of one. Stops at a mark that hides the rest of the line. Such
    /// a mark inside a word, as in `acme#port`, belongs to the word.
    fn skip_unexpected(&mut self) -> bool {
        let mut is_word = false;
        let mut comment = None;
        while let Some((c, len)) = self.char_at(self.pos) {
            let is_in_name = self.peek().is_some_and(is_identifier_body_byte);
            if !(is_unexpected(c) || is_invisible(c) || is_in_name)
                || self.is_comment_start()
                || self.at_slash_comment()
            {
                break;
            }
            if is_in_name || c.is_alphanumeric() {
                comment = None;
            } else if comment.is_none() && is_foreign_mark(self.source, self.pos) {
                comment = Some(self.pos);
            }
            is_word |= c.is_alphanumeric();
            self.pos += len;
        }
        self.pos = comment.unwrap_or(self.pos);
        is_word
    }

    /// Whether the keywords of a definition come next on the line, so that what stands here
    /// is its name.
    fn at_definition_keyword(&self) -> bool {
        let word = |at: usize| {
            let rest = self.source[at..].iter();
            let len = rest.take_while(|b| is_identifier_body_byte(**b)).count();
            (&self.source[at..at + len], at + len)
        };
        let (first, end) = word(self.after_blanks(self.pos));
        let kind = std::str::from_utf8(first).ok().and_then(lookup_keyword);
        kind.is_some_and(SyntaxKind::is_macro_keyword)
            || (kind == Some(SyntaxKind::KwObject)
                && word(self.after_blanks(end)).0 == b"IDENTIFIER")
    }

    /// Whether the word or number that ends here goes on with characters that no name has.
    /// Marks that show nothing do not count at its end, and other marks do not when nothing or
    /// a comment, also one of another language, follows them on the line.
    fn is_damaged(&self) -> bool {
        let mut at = self.pos;
        let mut has_mark = false;
        let mut has_comment = false;
        while let Some((c, len)) = self.char_at(at) {
            let rest = &self.source[at..];
            if rest.starts_with(b"--") || matches!(rest, [b'/', b'/' | b'*', ..]) {
                return false;
            }
            if is_identifier_body_byte(rest[0]) {
                return at > self.pos;
            }
            if is_unexpected(c) {
                if c.is_alphanumeric() {
                    return true;
                }
                has_mark = true;
                has_comment |= is_foreign_mark(self.source, at);
            } else if !is_invisible(c) {
                break;
            }
            at += len;
        }
        let rest = &self.source[self.after_blanks(at)..];
        let ends_line = matches!(rest, [] | [b'\n' | b'\r', ..]) || rest.starts_with(b"--");
        has_mark && !has_comment && !ends_line
    }

    /// Reads on over an unexpected character. No part of the word that it is in is a name or
    /// a number.
    fn scan_damaged(&mut self, start: usize) -> Token {
        let at = self.pos;
        self.skip_unexpected();
        self.unexpected_token(start, at)
    }

    /// Reports the unexpected character `at` in the text from `start` to here.
    fn unexpected_token(&mut self, start: usize, at: usize) -> Token {
        let span = self
            .document
            .range(at..at + 1)
            .expect("the unexpected character lies within the source document");
        self.emit_diagnostic(
            DiagCode::UnexpectedCharacter,
            span,
            format!("unexpected character: 0x{:02x}", self.source[at]),
        );
        self.token(SyntaxKind::ErrorToken, start)
    }

    // -- Identifier/keyword scanning --

    fn scan_identifier_or_keyword(&mut self) -> Token {
        let start = self.pos;
        let is_uppercase = self.source[self.pos].is_ascii_uppercase();
        self.pos += 1;

        loop {
            match self.peek() {
                Some(b) if b.is_ascii_alphanumeric() || b == b'_' => {
                    self.advance();
                }
                Some(b'-') => {
                    if self.is_comment_start() {
                        break;
                    }
                    self.advance();
                }
                _ => break,
            }
        }
        if self.is_damaged() {
            return self.scan_damaged(start);
        }

        let text = std::str::from_utf8(&self.source[start..self.pos])
            .expect("identifier bytes should be ASCII");

        if let Some(kind) = lookup_keyword(text) {
            match kind {
                SyntaxKind::KwMacro => {
                    self.state = LexerState::InMacro;
                }
                SyntaxKind::KwExports => {
                    self.state = LexerState::InExports;
                }
                _ => {}
            }
            return self.token(kind, start);
        }

        if is_forbidden_keyword(text) {
            return self.token(SyntaxKind::ForbiddenKeyword, start);
        }

        let kind = if is_uppercase {
            SyntaxKind::UppercaseIdent
        } else {
            SyntaxKind::LowercaseIdent
        };
        self.token(kind, start)
    }

    // -- Number scanning --

    fn scan_digits(&mut self) {
        while self.peek().is_some_and(|b| b.is_ascii_digit()) {
            self.advance();
        }
    }

    fn scan_number(&mut self) -> Token {
        self.scan_number_impl(false)
    }

    fn scan_negative_number(&mut self) -> Token {
        self.scan_number_impl(true)
    }

    fn scan_number_impl(&mut self, negative: bool) -> Token {
        let start = self.pos;
        if negative {
            self.advance(); // consume '-'
        }
        let digit_start = self.pos;
        self.scan_digits();
        // A word that starts with a digit, such as 100mbps or 2-wire, is a name.
        let rest = self.remaining();
        let rest = rest.strip_prefix(b"-").unwrap_or(rest);
        if !negative
            && rest
                .first()
                .is_some_and(|b| b.is_ascii_alphabetic() || *b == b'_')
        {
            self.pos = start;
            return self.scan_identifier_or_keyword();
        }
        if self.is_damaged() {
            return self.scan_damaged(start);
        }
        let kind = if negative {
            SyntaxKind::NegativeNumber
        } else {
            SyntaxKind::Number
        };
        let tok = self.token(kind, start);
        if self.pos - digit_start > 1 && self.source[digit_start] == b'0' {
            self.emit_diagnostic(
                DiagCode::NumberLeadingZero,
                self.span_from(start),
                "leading zero(s) on a number",
            );
        }
        tok
    }

    // -- String scanning --

    fn scan_quoted_string(&mut self) -> Token {
        let start = self.pos;
        self.advance(); // consume opening quote
        // Looked up once, at the first line that looks like code.
        let mut is_closed = None;
        // Lines in front of this place are comments. What is behind them was looked at.
        let mut comments_end = 0;

        loop {
            match self.peek() {
                None => return self.unterminated_string(start),
                Some(b'\n' | b'\r') => {
                    let line_end = self.pos;
                    self.skip_whitespace();
                    if self.is_fork || self.pos < comments_end {
                        continue;
                    }
                    if self.at_code_line()
                        && !*is_closed.get_or_insert_with(|| self.string_is_closed())
                    {
                        self.pos = line_end;
                        return self.unterminated_string(start);
                    }
                    comments_end = self.look_ahead().next_significant().span.byte_range().start;
                }
                Some(b'"') => {
                    if self.peek_at(1) == Some(b'"') {
                        self.advance();
                        self.advance();
                        continue;
                    }
                    self.advance();
                    return self.token(SyntaxKind::QuotedString, start);
                }
                _ => {
                    self.advance();
                }
            }
        }
    }

    fn unterminated_string(&mut self, start: usize) -> Token {
        let span = self.span_from(start);
        self.emit_diagnostic(
            DiagCode::UnterminatedString,
            span,
            "unterminated string literal",
        );
        self.token(SyntaxKind::QuotedString, start)
    }

    /// Whether a line in a string starts like a clause, an OID, a definition or a module.
    fn at_code_line(&self) -> bool {
        let [first, second, third] = self.look_ahead().next_kinds();
        first.is_clause_keyword()
            || (first == SyntaxKind::ColonColonEqual
                && matches!(second, SyntaxKind::LBrace | SyntaxKind::Number))
            || starts_definition(first, second, third)
            || self.at_full_module_header()
    }

    /// Whether the string around this place ends at the next quote. When its closing quote is
    /// missing, the next one opens another string, and what comes after that is no clause.
    fn string_is_closed(&self) -> bool {
        let mut lexer = self.look_ahead();
        loop {
            match lexer.advance() {
                None => return false,
                Some(b'"') if lexer.peek() == Some(b'"') => lexer.pos += 1,
                Some(b'"') => break,
                Some(_) => {}
            }
        }
        let [first, second, third] = lexer.next_kinds();
        first.is_clause_keyword()
            || matches!(
                first,
                SyntaxKind::ColonColonEqual
                    | SyntaxKind::RBrace
                    | SyntaxKind::KwObject
                    | SyntaxKind::KwEnd
                    | SyntaxKind::EofToken
                    | SyntaxKind::Dot
                    | SyntaxKind::Comma
                    | SyntaxKind::Semicolon
                    | SyntaxKind::Colon
            )
            || starts_definition(first, second, third)
    }

    fn scan_hex_or_bin_string(&mut self) -> Token {
        let start = self.pos;
        self.advance(); // consume opening quote

        let mut content_len = 0usize;
        // Collect positions and characters of non-whitespace content for validation.
        let mut content_chars: Vec<(usize, u8)> = Vec::new();
        // A literal of several lines has only hex digits.
        let mut is_text = false;
        let mut has_lines = false;
        while !(is_text && has_lines) {
            match self.peek() {
                None | Some(b'\'') => break,
                Some(b) => {
                    has_lines |= matches!(b, b'\n' | b'\r');
                    if !matches!(b, b' ' | b'\t' | b'\n' | b'\r') {
                        content_chars.push((self.pos, b));
                        content_len += 1;
                        is_text |= !b.is_ascii_hexdigit();
                    }
                    self.advance();
                }
            }
        }

        if self.peek() != Some(b'\'') || (is_text && has_lines) {
            // An apostrophe in front of text opens no literal, and the text is read.
            if is_text {
                self.pos = start + 1;
            }
            let span = self.span_from(start);
            self.emit_diagnostic(
                DiagCode::UnterminatedHexBinStr,
                span,
                "unterminated hex/binary string",
            );
            return self.token(SyntaxKind::ErrorToken, start);
        }
        self.advance(); // consume closing quote

        let suffix = self.peek();
        match suffix {
            Some(b'H' | b'h') => {
                self.advance();
                for &(char_pos, b) in &content_chars {
                    if !b.is_ascii_hexdigit() {
                        let span = self
                            .document
                            .range(char_pos..char_pos + 1)
                            .expect("scanned character lies within the source document");
                        self.emit_diagnostic(
                            DiagCode::HexStringInvalidChar,
                            span,
                            format!("invalid character '{}' in hex string", char::from(b),),
                        );
                    }
                }
                if content_len > 0 && !content_len.is_multiple_of(2) {
                    let span = self.span_from(start);
                    self.emit_diagnostic(
                        DiagCode::HexStringMul2,
                        span,
                        format!("hex string length {} is not a multiple of 2", content_len),
                    );
                }
                self.token(SyntaxKind::HexString, start)
            }
            Some(b'B' | b'b') => {
                self.advance();
                for &(char_pos, b) in &content_chars {
                    if !matches!(b, b'0' | b'1') {
                        let span = self
                            .document
                            .range(char_pos..char_pos + 1)
                            .expect("scanned character lies within the source document");
                        self.emit_diagnostic(
                            DiagCode::BinStringInvalidChar,
                            span,
                            format!("invalid character '{}' in binary string", char::from(b),),
                        );
                    }
                }
                if content_len > 0 && !content_len.is_multiple_of(8) {
                    let span = self.span_from(start);
                    self.emit_diagnostic(
                        DiagCode::BinStringMul8,
                        span,
                        format!(
                            "binary string length {} is not a multiple of 8",
                            content_len
                        ),
                    );
                }
                self.token(SyntaxKind::BinString, start)
            }
            _ => {
                let span = self.span_from(start);
                self.emit_diagnostic(
                    DiagCode::MissingHexBinSuffix,
                    span,
                    "expected 'H' or 'B' suffix for hex/binary string",
                );
                self.token(SyntaxKind::ErrorToken, start)
            }
        }
    }

    // -- Comment handling --

    fn try_consume_triple_dash_eol(&mut self) -> bool {
        if !self.remaining().starts_with(b"---") {
            return false;
        }

        // Blanks at the end of the line do not count.
        let end = self.after_blanks(self.pos + 3);
        match self.source.get(end) {
            None | Some(b'\n') | Some(b'\r') => {
                self.pos += 3;
                if self.mode == LexerMode::Semantic {
                    self.pos = end;
                    self.skip_line_ending();
                }
                true
            }
            _ => false,
        }
    }

    /// Consume comment text and return a Comment token.
    /// The range covers from '--' through comment text, excluding the trailing newline.
    fn emit_comment(&mut self) -> Token {
        self.skip_comment_body(true);
        let tok = self.token(SyntaxKind::Comment, self.comment_start);
        // Semantic mode historically consumes the trailing newline. Lossless
        // mode leaves it for the following whitespace token.
        if self.mode == LexerMode::Semantic
            && let Some(b) = self.peek()
            && (b == b'\n' || b == b'\r')
        {
            self.skip_line_ending();
        }
        self.state = LexerState::Normal;
        tok
    }

    /// Scan forward past comment text. Stops at EOF, newline (without consuming),
    /// or "--" terminator (consuming both dashes). When handle_triple_dash is true,
    /// "---" followed by EOL is also treated as a terminator.
    fn skip_comment_body(&mut self, handle_triple_dash: bool) {
        loop {
            match self.peek() {
                None | Some(b'\n') | Some(b'\r') => return,
                Some(b'-') => {
                    if handle_triple_dash && self.try_consume_triple_dash_eol() {
                        return;
                    }
                    if self.is_comment_start() {
                        self.pos += 2;
                        return;
                    }
                    self.advance();
                }
                _ => {
                    self.advance();
                }
            }
        }
    }

    fn skip_comment_inline(&mut self) {
        self.pos += 2; // consume '--'
        self.skip_comment_body(false);
    }

    /// The next token that is no comment.
    fn next_significant(&mut self) -> Token {
        loop {
            let token = self.next_token();
            if token.kind != SyntaxKind::Comment {
                return token;
            }
        }
    }

    fn next_kind(&mut self) -> SyntaxKind {
        self.next_significant().kind
    }

    /// The kinds of the next three tokens. The lexer would skip a body after MACRO or
    /// EXPORTS, so nothing is read after these.
    fn next_kinds(&mut self) -> [SyntaxKind; 3] {
        let mut kinds = [SyntaxKind::EofToken; 3];
        for kind in &mut kinds {
            *kind = self.next_kind();
            if matches!(kind, SyntaxKind::KwMacro | SyntaxKind::KwExports) {
                break;
            }
        }
        kinds
    }

    /// A lexer that reads from here what a skipped body or a string hides.
    fn look_ahead(&self) -> Self {
        let mut lexer = self.fork();
        lexer.state = LexerState::Normal;
        lexer.mode = LexerMode::Semantic;
        lexer
    }

    fn at_word(&self) -> bool {
        self.peek().is_some_and(|byte| byte.is_ascii_alphanumeric())
    }

    /// When the header of a module starts here, at the start of a word, a lexer after its
    /// DEFINITIONS.
    fn after_module_name(&self) -> Option<Self> {
        let mut lexer = self.look_ahead();
        if !self.at_word() || !lexer.next_kind().is_name() {
            return None;
        }
        let mut kind = lexer.next_kind();
        // The OID of the module.
        if kind == SyntaxKind::LBrace {
            while kind != SyntaxKind::RBrace {
                kind = lexer.next_kind();
                if ends_module_oid(kind) {
                    return None;
                }
            }
            kind = lexer.next_kind();
        }
        (kind == SyntaxKind::KwDefinitions).then_some(lexer)
    }

    /// Whether the header of a module starts here, at the start of a word. A body that never
    /// ends stops there.
    fn at_module_header(&self) -> bool {
        self.after_module_name().is_some()
    }

    /// Like `at_module_header`, up to the BEGIN. A string can speak about `DEFINITIONS`.
    fn at_full_module_header(&self) -> bool {
        self.after_module_name().is_some_and(|mut lexer| {
            lexer.next_kind() == SyntaxKind::ColonColonEqual
                && lexer.next_kind() == SyntaxKind::KwBegin
        })
    }

    /// Whether an EXPORTS list ends here without its `;`: in front of the imports, a
    /// definition, the end of the module, or the next module.
    fn at_exports_end(&self) -> bool {
        if !self.at_word() {
            return false;
        }
        let [first, second, third] = self.look_ahead().next_kinds();
        matches!(first, SyntaxKind::KwImports | SyntaxKind::KwEnd)
            || starts_definition(first, second, third)
            || self.at_module_header()
    }

    /// Skips one byte, or a word or number whole, so that no part of it is read as a word.
    fn skip_word(&mut self) {
        if !self.at_unexpected() {
            let first = self.advance();
            if first.is_none_or(|byte| byte == b'-' || !is_identifier_body_byte(byte)) {
                return;
            }
            while self.peek().is_some_and(is_identifier_body_byte) && !self.is_comment_start() {
                self.advance();
            }
        }
        if self.at_unexpected() {
            self.skip_unexpected();
        }
    }

    /// Ends a MACRO or EXPORTS body here, without its own end.
    fn end_body_here(&mut self, opaque_start: usize) -> Option<Token> {
        self.state = LexerState::Normal;
        (self.mode == LexerMode::Lossless && self.pos > opaque_start)
            .then(|| self.token(SyntaxKind::OpaqueText, opaque_start))
    }

    // -- MACRO body skipping --

    fn skip_macro_body(&mut self) -> Option<Token> {
        let opaque_start = self.pos;
        let mut in_quoted_string = false;

        loop {
            let blank_start = self.pos;
            self.skip_whitespace();

            if self.is_eof() {
                let start = self.pos;
                self.state = LexerState::Normal;
                return if self.mode == LexerMode::Lossless && start > opaque_start {
                    Some(self.token(SyntaxKind::OpaqueText, opaque_start))
                } else {
                    Some(self.token(SyntaxKind::EofToken, start))
                };
            }

            if in_quoted_string && self.peek() == Some(b'"') && self.peek_at(1) == Some(b'"') {
                self.advance();
                self.advance();
                continue;
            }

            if self.peek() == Some(b'"') {
                in_quoted_string = !in_quoted_string;
                self.advance();
                continue;
            }

            if in_quoted_string {
                let blanks = &self.source[blank_start..self.pos];
                if blanks.iter().any(|b| matches!(b, b'\n' | b'\r')) && self.at_full_module_header()
                {
                    return self.end_body_here(opaque_start);
                }
                self.advance();
                continue;
            }

            if self.is_comment_start() {
                self.skip_comment_inline();
                continue;
            }

            if self.at_foreign_comment() {
                self.skip_foreign_comment();
                continue;
            }

            if self.at_module_header() {
                return self.end_body_here(opaque_start);
            }

            let start = self.pos;
            self.skip_word();
            if &self.source[start..self.pos] == b"END" {
                self.state = LexerState::Normal;
                if self.mode == LexerMode::Lossless {
                    self.pos = start;
                    return (start > opaque_start)
                        .then(|| self.token(SyntaxKind::OpaqueText, opaque_start));
                }
                return Some(self.token(SyntaxKind::KwEnd, start));
            }
        }
    }

    // -- EXPORTS body skipping --

    fn skip_exports_body(&mut self) -> Option<Token> {
        let opaque_start = self.pos;
        loop {
            match self.peek() {
                None => {
                    let start = self.pos;
                    self.state = LexerState::Normal;
                    return if self.mode == LexerMode::Lossless && start > opaque_start {
                        Some(self.token(SyntaxKind::OpaqueText, opaque_start))
                    } else {
                        Some(self.token(SyntaxKind::EofToken, start))
                    };
                }
                Some(b';') => {
                    let start = self.pos;
                    self.state = LexerState::Normal;
                    if self.mode == LexerMode::Lossless {
                        return (start > opaque_start)
                            .then(|| self.token(SyntaxKind::OpaqueText, opaque_start));
                    }
                    self.advance();
                    return Some(self.token(SyntaxKind::Semicolon, start));
                }
                _ if self.is_comment_start() => {
                    self.skip_comment_inline();
                }
                _ if self.at_foreign_comment() => self.skip_foreign_comment(),
                _ if self.blank_len(self.pos) > 0 => self.skip_whitespace(),
                _ if self.at_exports_end() => {
                    return self.end_body_here(opaque_start);
                }
                _ => self.skip_word(),
            }
        }
    }

    /// Whether an unexpected character was skipped in this part of the text.
    pub(crate) fn skipped_in(&self, range: std::ops::Range<usize>) -> bool {
        any_in(&self.skipped, range)
    }

    /// Whether a mark hid the rest of its line in this part of the text.
    pub(crate) fn hidden_in(&self, range: std::ops::Range<usize>) -> bool {
        any_in(&self.hidden, range)
    }

    /// Returns diagnostics accumulated so far during tokenization.
    pub fn diagnostics(&self) -> &[Diagnostic] {
        &self.diagnostics
    }
}

/// Yields tokens until EOF is reached. The EOF token itself is not yielded;
/// the iterator simply returns `None`. Use [`Lexer::tokenize`] if you need
/// the final EOF token included.
impl<'src, 'cfg> Iterator for Lexer<'src, 'cfg> {
    type Item = Token;

    fn next(&mut self) -> Option<Token> {
        let tok = self.next_token();
        if tok.kind == SyntaxKind::EofToken {
            None
        } else {
            Some(tok)
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::source::{SourceOrigin, SourceSet};
    use std::sync::Arc;

    fn with_document<T>(input: &str, f: impl FnOnce(&SourceDocument) -> T) -> T {
        with_bytes_document(input.as_bytes(), f)
    }

    fn with_bytes_document<T>(input: &[u8], f: impl FnOnce(&SourceDocument) -> T) -> T {
        let mut sources = SourceSet::new();
        let id = sources
            .insert(
                SourceOrigin::memory("lexer-test"),
                "lexer-test",
                Arc::from(input),
            )
            .unwrap();
        f(sources.get(id).unwrap())
    }

    fn tokenize(input: &str) -> Vec<Token> {
        let cfg = DiagnosticConfig::default();
        with_document(input, |document| {
            let lexer = Lexer::new(document, &cfg);
            let (tokens, _) = lexer.tokenize();
            tokens
        })
    }

    fn tokenize_with_diags(input: &str) -> (Vec<Token>, Vec<Diagnostic>) {
        let cfg = DiagnosticConfig::verbose();
        with_document(input, |document| Lexer::new(document, &cfg).tokenize())
    }

    fn kinds(tokens: &[Token]) -> Vec<SyntaxKind> {
        tokens.iter().map(|t| t.kind).collect()
    }

    fn assert_lossless(input: &[u8]) -> (Vec<Token>, Vec<Diagnostic>) {
        let cfg = DiagnosticConfig::verbose();
        with_bytes_document(input, |document| {
            let (tokens, diagnostics) = crate::token::tokenize_lossless_with_config(document, &cfg);
            let mut cursor = 0;
            let mut reconstructed = Vec::with_capacity(input.len());

            for token in &tokens {
                let range = token.span.byte_range();
                assert_eq!(token.span.source(), document.id());
                assert_eq!(range.start, cursor, "gap or overlap before {token:?}");
                if token.kind == SyntaxKind::EofToken {
                    assert_eq!(range, input.len()..input.len());
                } else {
                    assert!(range.start < range.end, "empty non-EOF token: {token:?}");
                    reconstructed.extend_from_slice(document.slice(token.span).unwrap());
                    cursor = range.end;
                }
            }

            assert_eq!(tokens.last().unwrap().kind, SyntaxKind::EofToken);
            assert_eq!(cursor, input.len());
            assert_eq!(reconstructed, input);
            (tokens, diagnostics)
        })
    }

    fn text_of<'a>(source: &'a str, token: &Token) -> &'a str {
        &source[token.span.byte_range()]
    }

    #[test]
    fn empty_input() {
        let tokens = tokenize("");
        assert_eq!(kinds(&tokens), vec![SyntaxKind::EofToken]);
        assert_eq!(tokens[0].span.byte_range(), 0..0);
    }

    #[test]
    fn token_ranges_identify_the_lexed_document() {
        let cfg = DiagnosticConfig::default();
        let mut sources = SourceSet::new();
        let first_id = sources
            .insert(
                SourceOrigin::memory("first"),
                "first",
                Arc::from(&b"first"[..]),
            )
            .unwrap();
        let second_id = sources
            .insert(
                SourceOrigin::memory("second"),
                "second",
                Arc::from(&b"second"[..]),
            )
            .unwrap();

        let (tokens, _) = Lexer::new(sources.get(second_id).unwrap(), &cfg).tokenize();
        assert!(tokens.iter().all(|token| token.span.source() == second_id));
        assert!(tokens.iter().all(|token| token.span.source() != first_id));
        assert_eq!(tokens.last().unwrap().span.byte_range(), 6..6);
    }

    #[test]
    fn whitespace_only() {
        let tokens = tokenize("   \t\n\r\n  ");
        assert_eq!(kinds(&tokens), vec![SyntaxKind::EofToken]);
    }

    #[test]
    fn punctuation() {
        let tokens = tokenize("[ ] { } ( ) ; , |");
        assert_eq!(
            kinds(&tokens),
            vec![
                SyntaxKind::LBracket,
                SyntaxKind::RBracket,
                SyntaxKind::LBrace,
                SyntaxKind::RBrace,
                SyntaxKind::LParen,
                SyntaxKind::RParen,
                SyntaxKind::Semicolon,
                SyntaxKind::Comma,
                SyntaxKind::Pipe,
                SyntaxKind::EofToken,
            ]
        );
    }

    #[test]
    fn dots_and_colons() {
        let tokens = tokenize(". .. : ::=");
        assert_eq!(
            kinds(&tokens),
            vec![
                SyntaxKind::Dot,
                SyntaxKind::DotDot,
                SyntaxKind::Colon,
                SyntaxKind::ColonColonEqual,
                SyntaxKind::EofToken,
            ]
        );
    }

    #[test]
    fn numbers() {
        let input = "0 42 100";
        let tokens = tokenize(input);
        assert_eq!(
            kinds(&tokens),
            vec![
                SyntaxKind::Number,
                SyntaxKind::Number,
                SyntaxKind::Number,
                SyntaxKind::EofToken,
            ]
        );
        assert_eq!(text_of(input, &tokens[0]), "0");
        assert_eq!(text_of(input, &tokens[1]), "42");
        assert_eq!(text_of(input, &tokens[2]), "100");
    }

    #[test]
    fn negative_numbers() {
        let input = "-1 -42";
        let tokens = tokenize(input);
        assert_eq!(
            kinds(&tokens),
            vec![
                SyntaxKind::NegativeNumber,
                SyntaxKind::NegativeNumber,
                SyntaxKind::EofToken,
            ]
        );
        assert_eq!(text_of(input, &tokens[0]), "-1");
        assert_eq!(text_of(input, &tokens[1]), "-42");
    }

    #[test]
    fn minus_not_negative() {
        let tokens = tokenize("- x");
        assert_eq!(
            kinds(&tokens),
            vec![
                SyntaxKind::Minus,
                SyntaxKind::LowercaseIdent,
                SyntaxKind::EofToken
            ]
        );
    }

    #[test]
    fn leading_zero_diagnostic() {
        let (tokens, diags) = tokenize_with_diags("007 -042");
        assert_eq!(
            kinds(&tokens),
            vec![
                SyntaxKind::Number,
                SyntaxKind::NegativeNumber,
                SyntaxKind::EofToken,
            ]
        );
        assert_eq!(diags.len(), 2);
        assert_eq!(diags[0].code, DiagCode::NumberLeadingZero);
        assert_eq!(diags[1].code, DiagCode::NumberLeadingZero);
        assert_eq!(diags[0].range.unwrap().byte_range(), 0..3);
        assert_eq!(diags[1].range.unwrap().byte_range(), 4..8);
        assert_eq!(
            diags[0].range.unwrap().source(),
            diags[1].range.unwrap().source()
        );
        assert!(diags.iter().all(|diagnostic| diagnostic.module.is_none()));
    }

    #[test]
    fn quoted_string() {
        let input = r#""hello world""#;
        let tokens = tokenize(input);
        assert_eq!(
            kinds(&tokens),
            vec![SyntaxKind::QuotedString, SyntaxKind::EofToken]
        );
        assert_eq!(text_of(input, &tokens[0]), r#""hello world""#);
    }

    #[test]
    fn quoted_string_retains_doubled_quotes_in_one_exact_token() {
        let input = r#""the ""quoted"" value" next"#;
        let (tokens, diagnostics) = tokenize_with_diags(input);
        assert_eq!(
            kinds(&tokens),
            vec![
                SyntaxKind::QuotedString,
                SyntaxKind::LowercaseIdent,
                SyntaxKind::EofToken
            ]
        );
        assert_eq!(text_of(input, &tokens[0]), r#""the ""quoted"" value""#);
        assert!(diagnostics.is_empty());
    }

    #[test]
    fn multiline_quoted_string() {
        let input = "\"line1\nline2\"";
        let tokens = tokenize(input);
        assert_eq!(
            kinds(&tokens),
            vec![SyntaxKind::QuotedString, SyntaxKind::EofToken]
        );
    }

    #[test]
    fn unterminated_string() {
        let (tokens, diags) = tokenize_with_diags("\"hello");
        assert_eq!(
            kinds(&tokens),
            vec![SyntaxKind::QuotedString, SyntaxKind::EofToken]
        );
        assert_eq!(diags.len(), 1);
        assert_eq!(diags[0].code, DiagCode::UnterminatedString);
    }

    #[test]
    fn hex_string() {
        let input = "'0A1B'H";
        let tokens = tokenize(input);
        assert_eq!(
            kinds(&tokens),
            vec![SyntaxKind::HexString, SyntaxKind::EofToken]
        );
    }

    #[test]
    fn bin_string() {
        let input = "'01010101'B";
        let tokens = tokenize(input);
        assert_eq!(
            kinds(&tokens),
            vec![SyntaxKind::BinString, SyntaxKind::EofToken]
        );
    }

    #[test]
    fn hex_string_odd_length() {
        let (tokens, diags) = tokenize_with_diags("'0A1'H");
        assert_eq!(
            kinds(&tokens),
            vec![SyntaxKind::HexString, SyntaxKind::EofToken]
        );
        assert_eq!(diags.len(), 1);
        assert_eq!(diags[0].code, DiagCode::HexStringMul2);
    }

    #[test]
    fn bin_string_bad_length() {
        let (tokens, diags) = tokenize_with_diags("'0101'B");
        assert_eq!(
            kinds(&tokens),
            vec![SyntaxKind::BinString, SyntaxKind::EofToken]
        );
        assert_eq!(diags.len(), 1);
        assert_eq!(diags[0].code, DiagCode::BinStringMul8);
    }

    #[test]
    fn hex_string_missing_suffix() {
        let (tokens, diags) = tokenize_with_diags("'0A1B'");
        assert_eq!(
            kinds(&tokens),
            vec![SyntaxKind::ErrorToken, SyntaxKind::EofToken]
        );
        assert_eq!(diags.len(), 1);
        assert_eq!(diags[0].code, DiagCode::MissingHexBinSuffix);
    }

    #[test]
    fn unterminated_hex_string() {
        let (tokens, diags) = tokenize_with_diags("'0A1B");
        assert_eq!(
            kinds(&tokens),
            vec![SyntaxKind::ErrorToken, SyntaxKind::EofToken]
        );
        assert_eq!(diags.len(), 1);
        assert_eq!(diags[0].code, DiagCode::UnterminatedHexBinStr);
    }

    #[test]
    fn hex_string_invalid_chars() {
        // 0A is valid, GZ are not valid hex digits
        let (tokens, diags) = tokenize_with_diags("'0AGZ'H");
        assert_eq!(
            kinds(&tokens),
            vec![SyntaxKind::HexString, SyntaxKind::EofToken]
        );
        let invalid_diags: Vec<_> = diags
            .iter()
            .filter(|d| d.code == DiagCode::HexStringInvalidChar)
            .collect();
        assert_eq!(invalid_diags.len(), 2);
        assert!(invalid_diags[0].message.contains("'G'"));
        assert!(invalid_diags[1].message.contains("'Z'"));
    }

    #[test]
    fn bin_string_invalid_chars() {
        let (tokens, diags) = tokenize_with_diags("'0102'B");
        assert_eq!(
            kinds(&tokens),
            vec![SyntaxKind::BinString, SyntaxKind::EofToken]
        );
        let invalid_diags: Vec<_> = diags
            .iter()
            .filter(|d| d.code == DiagCode::BinStringInvalidChar)
            .collect();
        assert_eq!(invalid_diags.len(), 1);
        assert!(invalid_diags[0].message.contains("'2'"));
    }

    #[test]
    fn hex_string_valid_no_invalid_char_diag() {
        let (tokens, diags) = tokenize_with_diags("'0A1B'H");
        assert_eq!(
            kinds(&tokens),
            vec![SyntaxKind::HexString, SyntaxKind::EofToken]
        );
        assert!(
            !diags
                .iter()
                .any(|d| d.code == DiagCode::HexStringInvalidChar),
        );
    }

    #[test]
    fn bin_string_valid_no_invalid_char_diag() {
        let (tokens, diags) = tokenize_with_diags("'01010101'B");
        assert_eq!(
            kinds(&tokens),
            vec![SyntaxKind::BinString, SyntaxKind::EofToken]
        );
        assert!(
            !diags
                .iter()
                .any(|d| d.code == DiagCode::BinStringInvalidChar),
        );
    }

    #[test]
    fn identifiers() {
        let input = "ifIndex SomeModule myVar";
        let tokens = tokenize(input);
        assert_eq!(
            kinds(&tokens),
            vec![
                SyntaxKind::LowercaseIdent,
                SyntaxKind::UppercaseIdent,
                SyntaxKind::LowercaseIdent,
                SyntaxKind::EofToken,
            ]
        );
        assert_eq!(text_of(input, &tokens[0]), "ifIndex");
        assert_eq!(text_of(input, &tokens[1]), "SomeModule");
        assert_eq!(text_of(input, &tokens[2]), "myVar");
    }

    #[test]
    fn identifier_with_hyphen() {
        let input = "some-name";
        let tokens = tokenize(input);
        assert_eq!(
            kinds(&tokens),
            vec![SyntaxKind::LowercaseIdent, SyntaxKind::EofToken]
        );
        assert_eq!(text_of(input, &tokens[0]), "some-name");
    }

    #[test]
    fn identifier_with_underscore() {
        let input = "some_name";
        let tokens = tokenize(input);
        assert_eq!(
            kinds(&tokens),
            vec![SyntaxKind::LowercaseIdent, SyntaxKind::EofToken]
        );
        assert_eq!(text_of(input, &tokens[0]), "some_name");
    }

    #[test]
    fn identifier_stops_at_comment() {
        let input = "name--comment";
        let tokens = tokenize(input);
        assert_eq!(
            kinds(&tokens),
            vec![
                SyntaxKind::LowercaseIdent,
                SyntaxKind::Comment,
                SyntaxKind::EofToken,
            ]
        );
        assert_eq!(text_of(input, &tokens[0]), "name");
    }

    #[test]
    fn keywords() {
        let input = "OBJECT-TYPE SYNTAX STATUS DESCRIPTION";
        let tokens = tokenize(input);
        assert_eq!(
            kinds(&tokens),
            vec![
                SyntaxKind::KwObjectType,
                SyntaxKind::KwSyntax,
                SyntaxKind::KwStatus,
                SyntaxKind::KwDescription,
                SyntaxKind::EofToken,
            ]
        );
    }

    #[test]
    fn status_access_keywords() {
        let input = "current deprecated read-only not-accessible";
        let tokens = tokenize(input);
        assert_eq!(
            kinds(&tokens),
            vec![
                SyntaxKind::KwCurrent,
                SyntaxKind::KwDeprecated,
                SyntaxKind::KwReadOnly,
                SyntaxKind::KwNotAccessible,
                SyntaxKind::EofToken,
            ]
        );
    }

    #[test]
    fn forbidden_keyword() {
        let input = "TRUE FALSE NULL OPTIONAL";
        let tokens = tokenize(input);
        assert_eq!(
            kinds(&tokens),
            vec![
                SyntaxKind::ForbiddenKeyword,
                SyntaxKind::ForbiddenKeyword,
                SyntaxKind::ForbiddenKeyword,
                SyntaxKind::ForbiddenKeyword,
                SyntaxKind::EofToken,
            ]
        );
    }

    #[test]
    fn comment_to_eol() {
        let input = "x -- this is a comment\ny";
        let tokens = tokenize(input);
        assert_eq!(
            kinds(&tokens),
            vec![
                SyntaxKind::LowercaseIdent,
                SyntaxKind::Comment,
                SyntaxKind::LowercaseIdent,
                SyntaxKind::EofToken,
            ]
        );
    }

    #[test]
    fn comment_terminated_by_double_dash() {
        let input = "x -- comment -- y";
        let tokens = tokenize(input);
        assert_eq!(
            kinds(&tokens),
            vec![
                SyntaxKind::LowercaseIdent,
                SyntaxKind::Comment,
                SyntaxKind::LowercaseIdent,
                SyntaxKind::EofToken,
            ]
        );
        assert_eq!(text_of(input, &tokens[1]), "-- comment --");
    }

    #[test]
    fn comment_at_eof() {
        let input = "x -- comment";
        let tokens = tokenize(input);
        assert_eq!(
            kinds(&tokens),
            vec![
                SyntaxKind::LowercaseIdent,
                SyntaxKind::Comment,
                SyntaxKind::EofToken,
            ]
        );
    }

    #[test]
    fn triple_dash_eol_terminates_comment() {
        let input = "-- comment---\nx";
        let tokens = tokenize(input);
        assert_eq!(
            kinds(&tokens),
            vec![
                SyntaxKind::Comment,
                SyntaxKind::LowercaseIdent,
                SyntaxKind::EofToken,
            ]
        );
    }

    #[test]
    fn macro_body_skipping() {
        // MACRO transitions to InMacro immediately, so ::= BEGIN and body
        // are consumed without emitting tokens. Only END exits InMacro.
        let input = "MACRO ::= BEGIN stuff END next";
        let tokens = tokenize(input);
        assert_eq!(
            kinds(&tokens),
            vec![
                SyntaxKind::KwMacro,
                SyntaxKind::KwEnd,
                SyntaxKind::LowercaseIdent,
                SyntaxKind::EofToken,
            ]
        );
    }

    #[test]
    fn macro_body_does_not_match_pretend() {
        // END inside "PRETEND" should not terminate macro body.
        let input = "MACRO ::= BEGIN PRETEND END next";
        let tokens = tokenize(input);
        let end_idx = tokens
            .iter()
            .position(|t| t.kind == SyntaxKind::KwEnd)
            .unwrap();
        // The END that terminates should be after PRETEND.
        let next_idx = tokens
            .iter()
            .position(|t| t.kind == SyntaxKind::LowercaseIdent)
            .unwrap();
        assert!(end_idx < next_idx);
    }

    #[test]
    fn macro_body_does_not_end_inside_multiline_quoted_string() {
        let input = "MACRO ::= BEGIN TYPE NOTATION ::= \"quoted\nEND\ntext\" END next";
        let (tokens, diags) = tokenize_with_diags(input);

        assert_eq!(
            kinds(&tokens),
            vec![
                SyntaxKind::KwMacro,
                SyntaxKind::KwEnd,
                SyntaxKind::LowercaseIdent,
                SyntaxKind::EofToken,
            ]
        );
        assert_eq!(text_of(input, &tokens[1]), "END");
        assert_eq!(
            tokens[1].span.start().as_usize(),
            input.rfind("END").unwrap()
        );
        assert!(diags.is_empty());
    }

    #[test]
    fn exports_body_skipping() {
        let input = "EXPORTS foo, bar; next";
        let tokens = tokenize(input);
        assert_eq!(
            kinds(&tokens),
            vec![
                SyntaxKind::KwExports,
                SyntaxKind::Semicolon,
                SyntaxKind::LowercaseIdent,
                SyntaxKind::EofToken,
            ]
        );
    }

    #[test]
    fn exports_body_ignores_comment_semicolons() {
        for input in [
            "EXPORTS foo -- ignored;\nbar; next",
            "EXPORTS foo -- ignored; -- bar; next",
        ] {
            let tokens = tokenize(input);
            assert_eq!(
                kinds(&tokens),
                vec![
                    SyntaxKind::KwExports,
                    SyntaxKind::Semicolon,
                    SyntaxKind::LowercaseIdent,
                    SyntaxKind::EofToken,
                ]
            );
            assert_eq!(tokens[1].span.start().as_usize(), input.rfind(';').unwrap());
        }
    }

    #[test]
    fn unexpected_character() {
        let (tokens, diags) = tokenize_with_diags("x @ y");
        // Only the @ is skipped.
        assert_eq!(diags.len(), 1);
        assert_eq!(diags[0].code, DiagCode::UnexpectedCharacter);
        assert_eq!(
            kinds(&tokens),
            vec![
                SyntaxKind::LowercaseIdent,
                SyntaxKind::LowercaseIdent,
                SyntaxKind::EofToken
            ]
        );
    }

    #[test]
    fn realistic_snippet() {
        let input = r#"IF-MIB DEFINITIONS ::= BEGIN

IMPORTS
    MODULE-IDENTITY, OBJECT-TYPE, Integer32
        FROM SNMPv2-SMI;

ifMIB MODULE-IDENTITY
    LAST-UPDATED "200006140000Z"
    ORGANIZATION "IETF"
    CONTACT-INFO ""
    DESCRIPTION
        "The MIB module to describe interfaces."
    ::= { mib-2 31 }

END
"#;
        let tokens = tokenize(input);
        // Should not panic and should end with Eof
        assert_eq!(tokens.last().unwrap().kind, SyntaxKind::EofToken);
        // Should contain expected keywords
        let k = kinds(&tokens);
        assert!(k.contains(&SyntaxKind::KwDefinitions));
        assert!(k.contains(&SyntaxKind::ColonColonEqual));
        assert!(k.contains(&SyntaxKind::KwBegin));
        assert!(k.contains(&SyntaxKind::KwImports));
        assert!(k.contains(&SyntaxKind::KwModuleIdentity));
        assert!(k.contains(&SyntaxKind::KwEnd));
    }

    #[test]
    fn hex_string_with_whitespace() {
        let input = "'0A 1B\n2C'H";
        let tokens = tokenize(input);
        assert_eq!(
            kinds(&tokens),
            vec![SyntaxKind::HexString, SyntaxKind::EofToken]
        );
    }

    #[test]
    fn empty_hex_string() {
        let input = "''H";
        let tokens = tokenize(input);
        assert_eq!(
            kinds(&tokens),
            vec![SyntaxKind::HexString, SyntaxKind::EofToken]
        );
    }

    #[test]
    fn type_keywords() {
        let input = "INTEGER Counter32 IpAddress OCTET STRING BITS";
        let tokens = tokenize(input);
        assert_eq!(
            kinds(&tokens),
            vec![
                SyntaxKind::KwInteger,
                SyntaxKind::KwCounter32,
                SyntaxKind::KwIpAddress,
                SyntaxKind::KwOctet,
                SyntaxKind::KwString,
                SyntaxKind::KwBits,
                SyntaxKind::EofToken,
            ]
        );
    }

    #[test]
    fn colon_not_cce() {
        let input = ": ::";
        let tokens = tokenize(input);
        assert_eq!(
            kinds(&tokens),
            vec![
                SyntaxKind::Colon,
                SyntaxKind::Colon,
                SyntaxKind::Colon,
                SyntaxKind::EofToken,
            ]
        );
    }

    #[test]
    fn span_offsets_correct() {
        let input = "abc 123";
        let tokens = tokenize(input);
        assert_eq!(tokens[0].span.start().get(), 0);
        assert_eq!(tokens[0].span.end().get(), 3);
        assert_eq!(tokens[1].span.start().get(), 4);
        assert_eq!(tokens[1].span.end().get(), 7);
    }

    #[test]
    fn lossless_adjacent_trivia_and_comment_at_eof() {
        let input = b"x \t--one----two--\r\n y--tail";
        let (tokens, diagnostics) = assert_lossless(input);

        assert_eq!(
            kinds(&tokens),
            vec![
                SyntaxKind::LowercaseIdent,
                SyntaxKind::Whitespace,
                SyntaxKind::Comment,
                SyntaxKind::Comment,
                SyntaxKind::Whitespace,
                SyntaxKind::LowercaseIdent,
                SyntaxKind::Comment,
                SyntaxKind::EofToken,
            ]
        );
        assert_eq!(&input[tokens[1].span.byte_range()], b" \t");
        assert_eq!(&input[tokens[2].span.byte_range()], b"--one--");
        assert_eq!(&input[tokens[3].span.byte_range()], b"--two--");
        assert_eq!(&input[tokens[4].span.byte_range()], b"\r\n ");
        assert_eq!(&input[tokens[6].span.byte_range()], b"--tail");
        assert!(diagnostics.is_empty());
    }

    #[test]
    fn lossless_preserves_each_line_ending_form() {
        let input = b"a\rb\nc\r\nd";
        let (tokens, diagnostics) = assert_lossless(input);

        assert_eq!(
            kinds(&tokens),
            vec![
                SyntaxKind::LowercaseIdent,
                SyntaxKind::Whitespace,
                SyntaxKind::LowercaseIdent,
                SyntaxKind::Whitespace,
                SyntaxKind::LowercaseIdent,
                SyntaxKind::Whitespace,
                SyntaxKind::LowercaseIdent,
                SyntaxKind::EofToken,
            ]
        );
        assert_eq!(&input[tokens[1].span.byte_range()], b"\r");
        assert_eq!(&input[tokens[3].span.byte_range()], b"\n");
        assert_eq!(&input[tokens[5].span.byte_range()], b"\r\n");
        assert!(diagnostics.is_empty());
    }

    #[test]
    fn lossless_preserves_invalid_byte_recovery() {
        let input = b"x \xff rest\r\nz";
        let (tokens, diagnostics) = assert_lossless(input);

        assert_eq!(
            kinds(&tokens),
            vec![
                SyntaxKind::LowercaseIdent,
                SyntaxKind::Whitespace,
                SyntaxKind::ErrorToken,
                SyntaxKind::Whitespace,
                SyntaxKind::LowercaseIdent,
                SyntaxKind::Whitespace,
                SyntaxKind::LowercaseIdent,
                SyntaxKind::EofToken,
            ]
        );
        assert_eq!(&input[tokens[2].span.byte_range()], b"\xff");
        assert_eq!(&input[tokens[5].span.byte_range()], b"\r\n");
        assert_eq!(diagnostics.len(), 1);
        assert_eq!(diagnostics[0].code, DiagCode::UnexpectedCharacter);
        assert_eq!(diagnostics[0].range.unwrap().byte_range(), 2..3);

        let cfg = DiagnosticConfig::verbose();
        with_bytes_document(input, |document| {
            let (semantic, semantic_diagnostics) = Lexer::new(document, &cfg).tokenize();
            assert_eq!(
                kinds(&semantic),
                vec![
                    SyntaxKind::LowercaseIdent,
                    SyntaxKind::ErrorToken,
                    SyntaxKind::LowercaseIdent,
                    SyntaxKind::LowercaseIdent,
                    SyntaxKind::EofToken,
                ]
            );
            assert_eq!(semantic_diagnostics, diagnostics);
        });
    }

    #[test]
    fn lossless_preserves_exports_and_macro_bodies_as_opaque_text() {
        let input =
            b"EXPORTS foo -- semi; --\r\nbar; MACRO ::= BEGIN \"END\" -- END\r\nstuff END next";
        let (tokens, diagnostics) = assert_lossless(input);

        assert_eq!(
            kinds(&tokens),
            vec![
                SyntaxKind::KwExports,
                SyntaxKind::OpaqueText,
                SyntaxKind::Semicolon,
                SyntaxKind::Whitespace,
                SyntaxKind::KwMacro,
                SyntaxKind::OpaqueText,
                SyntaxKind::KwEnd,
                SyntaxKind::Whitespace,
                SyntaxKind::LowercaseIdent,
                SyntaxKind::EofToken,
            ]
        );
        assert_eq!(
            &input[tokens[1].span.byte_range()],
            b" foo -- semi; --\r\nbar"
        );
        assert_eq!(
            &input[tokens[5].span.byte_range()],
            b" ::= BEGIN \"END\" -- END\r\nstuff "
        );
        assert!(diagnostics.is_empty());
    }

    #[test]
    fn macro_end_inside_underscore_identifier_does_not_terminate_body() {
        let input = b"MACRO ::= BEGIN END_SUFFIX PREFIX_END FOO_END_BAR END next";
        let terminating_end = input.len() - b"END next".len();
        let (tokens, diagnostics) = assert_lossless(input);

        assert_eq!(
            kinds(&tokens),
            vec![
                SyntaxKind::KwMacro,
                SyntaxKind::OpaqueText,
                SyntaxKind::KwEnd,
                SyntaxKind::Whitespace,
                SyntaxKind::LowercaseIdent,
                SyntaxKind::EofToken,
            ]
        );
        assert_eq!(
            &input[tokens[1].span.byte_range()],
            b" ::= BEGIN END_SUFFIX PREFIX_END FOO_END_BAR "
        );
        assert_eq!(tokens[2].span.start().as_usize(), terminating_end);
        assert!(diagnostics.is_empty());

        let cfg = DiagnosticConfig::verbose();
        with_bytes_document(input, |document| {
            let (semantic, semantic_diagnostics) = Lexer::new(document, &cfg).tokenize();
            assert_eq!(
                kinds(&semantic),
                vec![
                    SyntaxKind::KwMacro,
                    SyntaxKind::KwEnd,
                    SyntaxKind::LowercaseIdent,
                    SyntaxKind::EofToken,
                ]
            );
            assert_eq!(semantic[1].span.start().as_usize(), terminating_end);
            assert!(semantic_diagnostics.is_empty());
        });
    }

    #[test]
    fn lossless_handles_empty_skipped_bodies() {
        let (exports_tokens, exports_diagnostics) = assert_lossless(b"EXPORTS;");
        assert_eq!(
            kinds(&exports_tokens),
            vec![
                SyntaxKind::KwExports,
                SyntaxKind::Semicolon,
                SyntaxKind::EofToken,
            ]
        );
        assert!(exports_diagnostics.is_empty());

        // A separator is required for MACRO and END to be distinct keywords;
        // that separator is the complete opaque body in this minimal case.
        let input = b"MACRO END";
        let (macro_tokens, macro_diagnostics) = assert_lossless(input);
        assert_eq!(
            kinds(&macro_tokens),
            vec![
                SyntaxKind::KwMacro,
                SyntaxKind::OpaqueText,
                SyntaxKind::KwEnd,
                SyntaxKind::EofToken,
            ]
        );
        assert_eq!(&input[macro_tokens[1].span.byte_range()], b" ");
        assert!(macro_diagnostics.is_empty());
    }

    #[test]
    fn lossless_resumes_after_skipped_bodies_across_modules() {
        let input = b"FIRST DEFINITIONS ::= BEGIN\n\
EXPORTS firstSymbol;\n\
END\n\
SECOND DEFINITIONS ::= BEGIN\n\
Legacy MACRO ::= BEGIN\n\
END\n\
END";
        let (tokens, diagnostics) = assert_lossless(input);

        assert_eq!(
            tokens
                .iter()
                .filter(|token| token.kind == SyntaxKind::KwDefinitions)
                .count(),
            2
        );
        assert_eq!(
            tokens
                .iter()
                .filter(|token| token.kind == SyntaxKind::KwBegin)
                .count(),
            2
        );
        assert_eq!(
            tokens
                .iter()
                .filter(|token| token.kind == SyntaxKind::KwEnd)
                .count(),
            3
        );
        assert_eq!(
            tokens
                .iter()
                .filter(|token| token.kind == SyntaxKind::OpaqueText)
                .count(),
            2
        );
        let second = tokens
            .iter()
            .find(|token| {
                token.kind == SyntaxKind::UppercaseIdent
                    && &input[token.span.byte_range()] == b"SECOND"
            })
            .expect("the second module header should be tokenized after EXPORTS");
        assert!(
            second.span.start().as_usize()
                > tokens
                    .iter()
                    .find(|token| token.kind == SyntaxKind::Semicolon)
                    .unwrap()
                    .span
                    .end()
                    .as_usize()
        );
        assert!(diagnostics.is_empty());
    }

    #[test]
    fn lossless_preserves_opaque_body_at_eof() {
        for input in [
            b"EXPORTS foo, bar".as_slice(),
            b"MACRO ::= BEGIN body".as_slice(),
        ] {
            let (tokens, diagnostics) = assert_lossless(input);
            assert_eq!(
                kinds(&tokens),
                vec![
                    if input.starts_with(b"EXPORTS") {
                        SyntaxKind::KwExports
                    } else {
                        SyntaxKind::KwMacro
                    },
                    SyntaxKind::OpaqueText,
                    SyntaxKind::EofToken,
                ]
            );
            assert!(diagnostics.is_empty());
        }
    }
}
