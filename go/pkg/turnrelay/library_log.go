package turnrelay

import (
	"context"
	"fmt"
	"log/slog"

	"github.com/pion/logging"
)

// libraryLog passes the library's messages on at debug level. Its warnings and
// errors describe single datagrams from the internet, so any sender could fill
// the log; the counters in the status document cover them.
type libraryLog struct {
	log *slog.Logger
}

// NewLogger implements logging.LoggerFactory.
func (l libraryLog) NewLogger(string) logging.LeveledLogger { return l }

func (l libraryLog) write(msg string) {
	l.log.Debug(msg)
}

// writef formats only when debug is on: the library logs every datagram.
func (l libraryLog) writef(format string, args ...any) {
	if l.log.Enabled(context.Background(), slog.LevelDebug) {
		l.log.Debug(fmt.Sprintf(format, args...))
	}
}

func (l libraryLog) Trace(msg string)                  { l.write(msg) }
func (l libraryLog) Tracef(format string, args ...any) { l.writef(format, args...) }
func (l libraryLog) Debug(msg string)                  { l.write(msg) }
func (l libraryLog) Debugf(format string, args ...any) { l.writef(format, args...) }
func (l libraryLog) Info(msg string)                   { l.write(msg) }
func (l libraryLog) Infof(format string, args ...any)  { l.writef(format, args...) }
func (l libraryLog) Warn(msg string)                   { l.write(msg) }
func (l libraryLog) Warnf(format string, args ...any)  { l.writef(format, args...) }
func (l libraryLog) Error(msg string)                  { l.write(msg) }
func (l libraryLog) Errorf(format string, args ...any) { l.writef(format, args...) }
