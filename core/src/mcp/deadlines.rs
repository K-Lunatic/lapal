//! Finds deadlines and exam dates in Korean text (TLS notices, lecture transcripts) on this computer, without an AI:
//! a date written the ways notices write them ("2026. 12. 15.(화)까지", "11월 17일까지", "10월26일(월) 오후 11시59분",
//! "2026.10.19 (월) 18:00", "~11/17") or said in class ("다음 주 금요일까지", "이번 주 수요일", "내일"), kept only
//! when its sentence is about an assignment, a submission or an exam.

/// A calendar date.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub struct Day {
    pub year: i32,
    pub month: u32,
    pub day: u32,
}

impl Day {
    pub fn iso(&self) -> String {
        format!("{:04}-{:02}-{:02}", self.year, self.month, self.day)
    }
    pub fn unix_days(&self) -> i64 {
        self.days()
    }
    fn days(&self) -> i64 {
        // Days since 1970-01-01 (Howard Hinnant's civil calendar algorithm).
        let y = self.year as i64 - if self.month <= 2 { 1 } else { 0 };
        let era = y.div_euclid(400);
        let yoe = y - era * 400;
        let m = self.month as i64;
        let doy = (153 * (if m > 2 { m - 3 } else { m + 9 }) + 2) / 5 + self.day as i64 - 1;
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
        era * 146097 + doe - 719468
    }
    fn from_days(z: i64) -> Day {
        let z = z + 719468;
        let era = z.div_euclid(146097);
        let doe = z - era * 146097;
        let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
        let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
        let mp = (5 * doy + 2) / 153;
        let day = (doy - (153 * mp + 2) / 5 + 1) as u32;
        let month = if mp < 10 { mp + 3 } else { mp - 9 } as u32;
        Day { year: (yoe + era * 400) as i32 + if month <= 2 { 1 } else { 0 }, month, day }
    }
    pub fn plus(&self, days: i64) -> Day {
        Day::from_days(self.days() + days)
    }
    /// 0 = Monday … 6 = Sunday.
    pub fn weekday(&self) -> i64 {
        (self.days() + 3).rem_euclid(7)
    }
    pub fn from_unix(seconds: i64, utc_offset_hours: i64) -> Day {
        Day::from_days((seconds + utc_offset_hours * 3600).div_euclid(86400))
    }
    fn valid(year: i32, month: u32, day: u32) -> Option<Day> {
        let d = Day { year, month, day };
        ((1..=12).contains(&month) && (1..=31).contains(&day) && Day::from_days(d.days()) == d).then_some(d)
    }
}

/// One deadline found: its day, time (HH:MM) when given, what it is, and the sentence it came from.
#[derive(Debug, Clone, PartialEq)]
pub struct Found {
    pub day: Day,
    pub time: Option<String>,
    pub label: &'static str,
    pub quote: String,
}

/// What a sentence is about, nearest to the date first. The label names the event.
const KINDS: [(&str, &str); 22] = [
    ("기말고사", "기말고사"), ("중간고사", "중간고사"), ("기말시험", "기말고사"), ("중간시험", "중간고사"), ("기말 시험", "기말고사"), ("중간 시험", "중간고사"), ("퀴즈", "퀴즈"),
    ("발표 자료", "발표 자료 제출"), ("발표", "발표"), ("계획서", "계획서 제출"), ("결과보고서", "결과보고서 제출"),
    ("보고서", "보고서 제출"), ("레포트", "레포트 제출"), ("리포트", "레포트 제출"), ("증빙", "증빙 업로드"), ("봉사", "봉사활동"),
    ("정정", "정정 요청"), ("프로젝트", "프로젝트"), ("과제", "과제"), ("시험", "시험"), ("제출", "제출"), ("마감", "마감"),
];

fn sentences(text: &str) -> Vec<String> {
    let mut out = Vec::new();
    let mut current = String::new();
    let chars: Vec<char> = text.chars().collect();
    for (i, &c) in chars.iter().enumerate() {
        // A period between digits is part of a date ("2026. 12. 15."), not the end of a sentence.
        let date_dot = c == '.' && (chars.get(i + 1).is_some_and(|n| n.is_ascii_digit() || *n == ' ' && chars.get(i + 2).is_some_and(char::is_ascii_digit))
            || chars.get(i + 1) == Some(&'(') || i > 0 && chars[i - 1].is_ascii_digit() && chars.get(i + 1).is_some_and(|n| *n == '(' || *n == ' ' && chars.get(i + 2) == Some(&'(')));
        let breaks = matches!(c, '\n' | '■' | '※' | '*' | '!' | '?' | '/') && !(c == '/' && i > 0 && chars[i - 1].is_ascii_digit())
            || c == '.' && !date_dot
            || c == '-' && chars.get(i + 1) == Some(&' ') && (i == 0 || chars[i - 1] == ' ');
        if breaks {
            if !current.trim().is_empty() { out.push(current.trim().to_string()); }
            current.clear();
        } else {
            current.push(c);
        }
    }
    if !current.trim().is_empty() { out.push(current.trim().to_string()); }
    out
}

fn number(chars: &[char], i: usize) -> Option<(u32, usize)> {
    let mut j = i;
    while j < chars.len() && chars[j].is_ascii_digit() && j - i < 4 { j += 1; }
    (j > i).then(|| (chars[i..j].iter().collect::<String>().parse().unwrap_or(0), j))
}

fn skip(chars: &[char], mut i: usize, set: &[char]) -> usize {
    while i < chars.len() && set.contains(&chars[i]) { i += 1; }
    i
}

/// A written date starting at `i`: (year if written, month, day, end index).
fn written_date(chars: &[char], i: usize) -> Option<(Option<i32>, u32, u32, usize)> {
    if i > 0 && chars[i - 1].is_ascii_digit() { return None; }
    let (a, j) = number(chars, i)?;
    // 2026. 12. 15. / 2026.10.19 / 2026년 10월 20일 / 2026-12-15
    if (2000..2100).contains(&a) {
        let j = skip(chars, j, &[' ', '.', '년', '-']);
        let (m, k) = number(chars, j)?;
        let k = skip(chars, k, &[' ', '.', '월', '-']);
        let (d, l) = number(chars, k)?;
        let l = skip(chars, l, &['일', '.']);
        return Some((Some(a as i32), m, d, l));
    }
    // 11월 17일 / 12월7일
    let k = skip(chars, j, &[' ']);
    if chars.get(k) == Some(&'월') {
        let k = skip(chars, k + 1, &[' ']);
        let (d, l) = number(chars, k)?;
        if chars.get(l) == Some(&'일') { return Some((None, a, d, l + 1)); }
    }
    // ~11/17 or 11/17(화) or 11/17까지
    if chars.get(j) == Some(&'/') {
        let (d, l) = number(chars, j + 1)?;
        let before = i > 0 && chars[i - 1] == '~';
        let after = chars.get(l) == Some(&'(') || chars[l..].iter().take(3).collect::<String>().starts_with("까지");
        if before || after { return Some((None, a, d, l)); }
    }
    None
}

const WEEKDAYS: [char; 7] = ['월', '화', '수', '목', '금', '토', '일'];

/// A spoken date starting at `i`, relative to `reference`: 다음 주 금요일, 이번 주 수요일, 금요일까지, 내일, 모레.
fn spoken_date(chars: &[char], i: usize, reference: Day) -> Option<(Day, usize)> {
    let rest: String = chars[i..].iter().take(12).collect();
    for (word, days) in [("내일", 1), ("모레", 2)] {
        if rest.starts_with(word) { return Some((reference.plus(days), i + word.chars().count())); }
    }
    let (week, j) = if rest.starts_with("다음 주") || rest.starts_with("다음주") {
        (1, i + if rest.starts_with("다음 주") { 4 } else { 3 })
    } else if rest.starts_with("이번 주") || rest.starts_with("이번주") {
        (0, i + if rest.starts_with("이번 주") { 4 } else { 3 })
    } else {
        (-1, i)
    };
    let j = skip(chars, j, &[' ']);
    let w = WEEKDAYS.iter().position(|d| chars.get(j) == Some(d))?;
    if chars.get(j + 1) != Some(&'요') || chars.get(j + 2) != Some(&'일') { return None; }
    let monday = reference.plus(-reference.weekday());
    let day = match week {
        1 => monday.plus(7 + w as i64),
        0 => monday.plus(w as i64),
        // A bare weekday: the next one from the reference day.
        _ => reference.plus((w as i64 - reference.weekday()).rem_euclid(7).max(1)),
    };
    // "X요일" alone only counts as a deadline when followed by 까지.
    let end = j + 3;
    if week < 0 && !chars[end..].iter().take(3).collect::<String>().starts_with("까지") { return None; }
    Some((day, end))
}

/// A time within a few characters after a date: 오후 11시59분, 12시, 18:00, 12:10~12:50 (the start).
fn time_after(chars: &[char], from: usize) -> Option<String> {
    let window: Vec<char> = chars[from..chars.len().min(from + 18)].to_vec();
    let mut i = 0;
    let mut afternoon = None;
    while i < window.len() {
        let rest: String = window[i..].iter().collect();
        if rest.starts_with("오후") { afternoon = Some(true); i += 2; continue; }
        if rest.starts_with("오전") { afternoon = Some(false); i += 2; continue; }
        if window[i].is_ascii_digit() && (i == 0 || !window[i - 1].is_ascii_digit()) {
            let (h, j) = number(&window, i)?;
            if window.get(j) == Some(&':') {
                let (m, _) = number(&window, j + 1)?;
                return (h < 24 && m < 60).then(|| format!("{h:02}:{m:02}"));
            }
            if window.get(j) == Some(&'시') {
                let k = skip(&window, j + 1, &[' ']);
                let m = number(&window, k).filter(|(_, e)| window.get(*e) == Some(&'분')).map(|(m, _)| m).unwrap_or(0);
                let h = match afternoon { Some(true) if h < 12 => h + 12, Some(false) if h == 12 => 0, _ => h };
                return (h < 24 && m < 60).then(|| format!("{h:02}:{m:02}"));
            }
            return None;
        }
        if matches!(window[i], '(' | ')' | ' ' | '월' | '화' | '수' | '목' | '금' | '토' | '일' | '요') { i += 1; continue; }
        return None;
    }
    None
}

fn kind(sentence: &[char], start: usize, end: usize) -> Option<&'static str> {
    let text: String = sentence.iter().collect();
    let until = sentence[end..].iter().take(3).collect::<String>().starts_with("까지");
    let mut best: Option<(usize, bool, &'static str)> = None;
    for (word, label) in KINDS {
        for (byte, _) in text.match_indices(word) {
            let at = text[..byte].chars().count();
            let after = at >= end;
            let distance = if after { at - end } else { start.saturating_sub(at + word.chars().count()) };
            // A specific word a little further away says more than a general one next to the date.
            let distance = distance + if matches!(label, "과제" | "시험" | "제출" | "마감" | "프로젝트") { 15 } else { 0 };
            // "…까지 X하세요" names the action after the date; "X 일시: …" names it before.
            let preferred = after == until;
            let better = match best {
                None => true,
                Some((d, p, _)) => (preferred && !p) || (preferred == p && distance < d),
            };
            if better { best = Some((distance, preferred, label)); }
        }
    }
    best.map(|(_, _, label)| label)
}

/// Deadlines in `text`. `context` (a notice title) says what a date is about when its sentence does not;
/// `reference` places dates written without a year (and spoken ones) near it.
pub fn find(text: &str, context: &str, reference: Day) -> Vec<Found> {
    let context: Vec<char> = context.chars().collect();
    let mut found = Vec::new();
    for sentence in sentences(text) {
        let chars: Vec<char> = sentence.chars().collect();
        let mut i = 0;
        while i < chars.len() {
            let date = written_date(&chars, i).and_then(|(year, month, day, end)| {
                let pick = |y: i32| Day::valid(y, month, day);
                let day = match year {
                    Some(y) => pick(y),
                    None => [reference.year, reference.year + 1, reference.year - 1].into_iter().filter_map(pick)
                        .min_by_key(|d| (d.days() - reference.days()).abs()),
                }?;
                Some((day, end))
            }).or_else(|| spoken_date(&chars, i, reference));
            let Some((day, end)) = date else { i += 1; continue };
            if let Some(label) = kind(&chars, i, end).or_else(|| kind(&context, context.len(), context.len())) {
                let time = time_after(&chars, end);
                if !found.iter().any(|f: &Found| f.day == day && f.label == label) {
                    found.push(Found { day, time, label, quote: sentence.chars().take(160).collect() });
                }
            }
            i = end;
        }
    }
    found
}

#[cfg(test)]
mod tests {
    use super::*;
    const DEC12: Day = Day { year: 2026, month: 12, day: 12 };

    fn one(text: &str, reference: Day) -> (String, Option<String>, &'static str) {
        let found = find(text, "", reference);
        assert_eq!(found.len(), 1, "{text}: {found:?}");
        (found[0].day.iso(), found[0].time.clone(), found[0].label)
    }

    #[test]
    fn notices_as_they_are_written() {
        assert_eq!(one("■ 정정 요청 안내 요청 기한: 2026. 12. 15.(화)까지 요청 방법: TLS 강의실 메시지", DEC12),
                   ("2026-12-15".into(), None, "정정 요청"));
        assert_eq!(one("- 제출 기한 : 11월 17일까지(이후 업로드 할 수 없음)", Day { year: 2026, month: 11, day: 9 }),
                   ("2026-11-17".into(), None, "제출"));
        assert_eq!(one("그곳에 레포트를 10월26일(월) 오후 11시59분까지 올려주세요.", Day { year: 2026, month: 10, day: 22 }),
                   ("2026-10-26".into(), Some("23:59".into()), "레포트 제출"));
        assert_eq!(one("기말고사 (대면 시험)일시: 12월 17일 (목) 12:10~12:50 장소: 자연과학관 502호", DEC12),
                   ("2026-12-17".into(), Some("12:10".into()), "기말고사"));
        assert_eq!(one("중간고사대면: 2026.10.19 (월) 18:00 장소: 자502", DEC12), ("2026-10-19".into(), Some("18:00".into()), "중간고사"));
        let exam = find("- 일 시 : 2026년 10월 20일(화) 12시 ~ 12시 50분 - 시험 범위 : 교재 1장~7장", "중간시험 일시 안내", DEC12);
        assert_eq!((exam[0].day.iso(), exam[0].time.clone(), exam[0].label), ("2026-10-20".into(), Some("12:00".into()), "중간고사"));
        assert_eq!(one("발표 자료 제출제출 기한: 12월 3일(목) 오후 1시까지제출 장소: 과제방", DEC12),
                   ("2026-12-03".into(), Some("13:00".into()), "발표 자료 제출"));
        assert_eq!(one("기말 프로젝트 계획서 제출 안내(~11/17)", Day { year: 2026, month: 11, day: 9 }).0, "2026-11-17");
    }

    #[test]
    fn said_in_class() {
        // 2026-12-04 is a Friday.
        let friday = Day { year: 2026, month: 12, day: 4 };
        assert_eq!(friday.weekday(), 4);
        assert_eq!(one("이번 과제는 다음 주 금요일까지 제출하세요", friday).0, "2026-12-11");
        assert_eq!(one("레포트는 수요일까지 올려 주세요", friday).0, "2026-12-09");
        assert_eq!(one("퀴즈는 내일 봅니다", friday).0, "2026-12-05");
    }

    #[test]
    fn ignores_dates_that_are_not_deadlines() {
        assert!(find("오늘은 11월 3일, 날씨가 좋네요", "", DEC12).is_empty());
        assert!(find("1/2 정도만 했어요", "", DEC12).is_empty());
        assert!(find("금요일에 봐요", "", DEC12).is_empty());
        assert!(find("교재 1장~7장 범위", "", DEC12).is_empty());
    }

    #[test]
    fn year_follows_the_reference() {
        assert_eq!(one("과제 1월 5일까지", DEC12).0, "2027-01-05");
        assert_eq!(Day::from_unix(818054401 + 978307200, 9).iso(), "2026-12-04");
    }
}
