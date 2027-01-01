/*
 * Copyright 2026 Carver Automation Corporation.
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *     http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */

use super::{EditOp, SourceLine};
use std::collections::HashMap;

/// Myers O((N+M)D) line diff with prefix/suffix trimming and patience-style
/// unique-line anchor splitting when a slice exceeds the Myers edit bound.
pub(super) fn compute_line_ops<'a>(
    old: &[SourceLine<'a>],
    new: &[SourceLine<'a>],
) -> Vec<EditOp<'a>> {
    const MAX_D: usize = 4096;

    enum Work {
        Range(usize, usize, usize, usize),
        EqualRange(usize, usize, usize),
    }

    let mut ops = Vec::with_capacity(old.len().max(new.len()));
    let mut stack = vec![Work::Range(0, old.len(), 0, new.len())];

    while let Some(item) = stack.pop() {
        match item {
            Work::EqualRange(o0, n0, len) => {
                for k in 0..len {
                    ops.push(EditOp::Equal(o0 + k + 1, n0 + k + 1, old[o0 + k]));
                }
            }
            Work::Range(mut o0, o1, mut n0, n1) => {
                while o0 < o1 && n0 < n1 && old[o0] == new[n0] {
                    ops.push(EditOp::Equal(o0 + 1, n0 + 1, old[o0]));
                    o0 += 1;
                    n0 += 1;
                }
                let mut om1 = o1;
                let mut nm1 = n1;
                while om1 > o0 && nm1 > n0 && old[om1 - 1] == new[nm1 - 1] {
                    om1 -= 1;
                    nm1 -= 1;
                }
                let suffix_len = o1 - om1;
                if suffix_len > 0 {
                    stack.push(Work::EqualRange(om1, nm1, suffix_len));
                }

                let old_mid = &old[o0..om1];
                let new_mid = &new[n0..nm1];
                if old_mid.is_empty() {
                    for (j, line) in new_mid.iter().enumerate() {
                        ops.push(EditOp::Insert(n0 + j + 1, *line));
                    }
                    continue;
                }
                if new_mid.is_empty() {
                    for (i, line) in old_mid.iter().enumerate() {
                        ops.push(EditOp::Delete(o0 + i + 1, *line));
                    }
                    continue;
                }

                if old_mid.len() + new_mid.len() <= MAX_D
                    && myers_diff(old_mid, new_mid, o0, n0, &mut ops, MAX_D)
                {
                    continue;
                }

                let anchors = patience_anchors(old_mid, new_mid);
                if !anchors.is_empty() {
                    // Coalesce consecutive anchors and push gaps/anchors in reverse order.
                    let mut segs: Vec<Work> = Vec::with_capacity(anchors.len() * 2 + 1);
                    let mut cur_o = 0usize;
                    let mut cur_n = 0usize;
                    let mut idx = 0usize;
                    while idx < anchors.len() {
                        let (a_o, a_n) = anchors[idx];
                        if cur_o < a_o || cur_n < a_n {
                            segs.push(Work::Range(o0 + cur_o, o0 + a_o, n0 + cur_n, n0 + a_n));
                        }
                        let mut run_len = 1usize;
                        while idx + run_len < anchors.len()
                            && anchors[idx + run_len] == (a_o + run_len, a_n + run_len)
                        {
                            run_len += 1;
                        }
                        segs.push(Work::EqualRange(o0 + a_o, n0 + a_n, run_len));
                        cur_o = a_o + run_len;
                        cur_n = a_n + run_len;
                        idx += run_len;
                    }
                    if cur_o < old_mid.len() || cur_n < new_mid.len() {
                        segs.push(Work::Range(o0 + cur_o, om1, n0 + cur_n, nm1));
                    }
                    for seg in segs.into_iter().rev() {
                        stack.push(seg);
                    }
                    continue;
                }

                if myers_diff(old_mid, new_mid, o0, n0, &mut ops, MAX_D) {
                    continue;
                }

                if let Some((best_o, best_n, best_len)) =
                    find_longest_common_block(old_mid, new_mid)
                {
                    let mut segs: Vec<Work> = Vec::with_capacity(3);
                    if best_o > 0 || best_n > 0 {
                        segs.push(Work::Range(o0, o0 + best_o, n0, n0 + best_n));
                    }
                    segs.push(Work::EqualRange(o0 + best_o, n0 + best_n, best_len));
                    if best_o + best_len < old_mid.len() || best_n + best_len < new_mid.len() {
                        segs.push(Work::Range(
                            o0 + best_o + best_len,
                            om1,
                            n0 + best_n + best_len,
                            nm1,
                        ));
                    }
                    for seg in segs.into_iter().rev() {
                        stack.push(seg);
                    }
                    continue;
                }

                for (i, line) in old_mid.iter().enumerate() {
                    ops.push(EditOp::Delete(o0 + i + 1, *line));
                }
                for (j, line) in new_mid.iter().enumerate() {
                    ops.push(EditOp::Insert(n0 + j + 1, *line));
                }
            }
        }
    }

    ops
}

fn find_longest_common_block<'a>(
    old: &[SourceLine<'a>],
    new: &[SourceLine<'a>],
) -> Option<(usize, usize, usize)> {
    const MAX_OCCURRENCES_PER_LINE: usize = 64;

    let mut new_positions: HashMap<SourceLine<'a>, Vec<usize>> = HashMap::with_capacity(new.len());
    for (j, line) in new.iter().enumerate() {
        let entry = new_positions.entry(*line).or_default();
        if entry.len() < MAX_OCCURRENCES_PER_LINE {
            entry.push(j);
        }
    }

    let mut best: Option<(usize, usize, usize)> = None;
    let mut best_freq = usize::MAX;
    let mut i = 0usize;

    while i < old.len() {
        let Some(positions) = new_positions.get(&old[i]) else {
            i += 1;
            continue;
        };

        let mut max_advance = 1usize;
        for &j in positions {
            let mut k = 0usize;
            while i + k < old.len() && j + k < new.len() && old[i + k] == new[j + k] {
                k += 1;
            }
            if k > max_advance {
                max_advance = k;
            }
            let freq = positions.len();
            let better = match best {
                None => k > 0,
                Some((_, _, best_len)) => k > best_len || (k == best_len && freq < best_freq),
            };
            if better {
                best = Some((i, j, k));
                best_freq = freq;
            }
        }
        i += max_advance;
    }

    best
}

fn patience_anchors<'a>(old: &[SourceLine<'a>], new: &[SourceLine<'a>]) -> Vec<(usize, usize)> {
    let mut old_counts: HashMap<SourceLine<'a>, usize> = HashMap::with_capacity(old.len());
    for line in old {
        *old_counts.entry(*line).or_insert(0) += 1;
    }

    let mut new_counts: HashMap<SourceLine<'a>, usize> = HashMap::with_capacity(new.len());
    let mut new_pos: HashMap<SourceLine<'a>, usize> = HashMap::with_capacity(new.len());
    for (j, line) in new.iter().enumerate() {
        *new_counts.entry(*line).or_insert(0) += 1;
        new_pos.insert(*line, j);
    }

    let mut pairs: Vec<(usize, usize)> = Vec::new();
    for (i, line) in old.iter().enumerate() {
        if old_counts.get(line) == Some(&1)
            && new_counts.get(line) == Some(&1)
            && let Some(&j) = new_pos.get(line)
        {
            pairs.push((i, j));
        }
    }
    if pairs.is_empty() {
        return pairs;
    }

    let mut tails: Vec<usize> = Vec::new();
    let mut prev: Vec<Option<usize>> = vec![None; pairs.len()];
    for idx in 0..pairs.len() {
        let target = pairs[idx].1;
        let pos = tails.partition_point(|&ti| pairs[ti].1 < target);
        if pos > 0 {
            prev[idx] = Some(tails[pos - 1]);
        }
        if pos == tails.len() {
            tails.push(idx);
        } else {
            tails[pos] = idx;
        }
    }

    let mut anchors = Vec::with_capacity(tails.len());
    let mut cur = tails.last().copied();
    while let Some(idx) = cur {
        anchors.push(pairs[idx]);
        cur = prev[idx];
    }
    anchors.reverse();
    anchors
}

fn myers_diff<'a>(
    old: &[SourceLine<'a>],
    new: &[SourceLine<'a>],
    old_offset: usize,
    new_offset: usize,
    out: &mut Vec<EditOp<'a>>,
    max_bound: usize,
) -> bool {
    let n = old.len();
    let m = new.len();
    if n == 0 {
        for (j, line) in new.iter().enumerate() {
            out.push(EditOp::Insert(new_offset + j + 1, *line));
        }
        return true;
    }
    if m == 0 {
        for (i, line) in old.iter().enumerate() {
            out.push(EditOp::Delete(old_offset + i + 1, *line));
        }
        return true;
    }

    let max_d = (n + m).min(max_bound);
    let v_offset = max_d as isize;
    let mut v = vec![0usize; 2 * max_d + 1];
    let mut trace: Vec<Vec<usize>> = Vec::new();
    let mut found_d: Option<usize> = None;

    'outer: for d in 0..=max_d {
        let mut x_d = vec![0usize; 2 * d + 1];
        let d_isize = d as isize;
        let mut k = -d_isize;
        while k <= d_isize {
            let idx = (k + v_offset) as usize;
            let mut x = if k == -d_isize || (k != d_isize && v[idx - 1] < v[idx + 1]) {
                v[idx + 1]
            } else {
                v[idx - 1] + 1
            };
            let mut y = (x as isize - k) as usize;
            while x < n && y < m && old[x] == new[y] {
                x += 1;
                y += 1;
            }
            v[idx] = x;
            x_d[(k + d_isize) as usize] = x;
            if x >= n && y >= m {
                trace.push(x_d);
                found_d = Some(d);
                break 'outer;
            }
            k += 2;
        }
        trace.push(x_d);
    }

    let Some(final_d) = found_d else {
        return false;
    };

    let mut rev_ops: Vec<EditOp<'a>> = Vec::new();
    let mut x = n;
    let mut y = m;

    for d in (1..=final_d).rev() {
        let prev = &trace[d - 1];
        let prev_d = (d - 1) as isize;
        let k = x as isize - y as isize;

        let prev_k = if k == -(d as isize)
            || (k != d as isize
                && prev[(k - 1 + prev_d) as usize] < prev[(k + 1 + prev_d) as usize])
        {
            k + 1
        } else {
            k - 1
        };

        let prev_x = prev[(prev_k + prev_d) as usize];
        let prev_y = (prev_x as isize - prev_k) as usize;

        while x > prev_x && y > prev_y {
            x -= 1;
            y -= 1;
            rev_ops.push(EditOp::Equal(
                old_offset + x + 1,
                new_offset + y + 1,
                old[x],
            ));
        }

        if x == prev_x {
            y -= 1;
            rev_ops.push(EditOp::Insert(new_offset + y + 1, new[y]));
        } else {
            x -= 1;
            rev_ops.push(EditOp::Delete(old_offset + x + 1, old[x]));
        }
    }

    while x > 0 && y > 0 {
        x -= 1;
        y -= 1;
        rev_ops.push(EditOp::Equal(
            old_offset + x + 1,
            new_offset + y + 1,
            old[x],
        ));
    }

    rev_ops.reverse();
    out.extend(rev_ops);
    true
}
