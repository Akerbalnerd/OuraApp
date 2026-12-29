//! Text and arrows for Brilliant Labs Frame, the smart glasses.
//!
//! Frame runs Lua it receives over Bluetooth, draws text without wrapping it, and has one font
//! with letters of different widths. So the layout is made here, and sent as small programs.
//! See <https://docs.brilliant.xyz/frame/frame-sdk-lua/>.

use crate::route::{Guidance, Turn};
use unicode_normalization::{char::is_combining_mark, UnicodeNormalization};

const WIDTH: u32 = 640;
const LINE_HEIGHT: u32 = 60;
const SPACING: u32 = 4;
/// Where the small print goes, below five lines of text.
const FOOTER_Y: u32 = 335;
const PROMPTER_LINES: usize = 5;

#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum FrameColor {
    White,
    Yellow,
    SkyBlue,
}

/// One line of text. The position is that of its upper left corner, counted from 1.
#[derive(Clone, Debug, PartialEq, Eq, uniffi::Record)]
pub struct FrameText {
    pub text: String,
    pub x: u32,
    pub y: u32,
    /// How wide Frame draws it, for a preview in another font.
    pub width: u32,
    pub color: FrameColor,
}

/// A filled white rectangle. The width is a multiple of 8.
#[derive(Clone, Debug, PartialEq, Eq, uniffi::Record)]
pub struct FrameBlock {
    pub x: u32,
    pub y: u32,
    pub width: u32,
    pub height: u32,
}

/// Everything on the 640 by 400 pixels of the display.
#[derive(Clone, Debug, Default, PartialEq, Eq, uniffi::Record)]
pub struct FramePage {
    pub texts: Vec<FrameText>,
    pub blocks: Vec<FrameBlock>,
}

/// Width of the printable ASCII letters from space on, and of U+00A1 to U+00FF, in pixels. 0 is
/// for those Frame has no picture of. From Brilliant Labs' frame-sdk (MIT licence).
#[rustfmt::skip]
const ASCII: [u8; 95] = [
    13, 5, 13, 19, 17, 34, 20, 5, 10, 11, 21, 19, 8, 17, 6, 0, 18, 16, 16,
    15, 18, 15, 17, 15, 18, 17, 6, 8, 19, 19, 19, 14, 31, 22, 18, 16, 19, 17,
    17, 18, 19, 12, 14, 19, 16, 23, 19, 20, 18, 22, 20, 17, 20, 19, 21, 23, 21,
    23, 17, 9, 15, 10, 20, 25, 11, 19, 18, 13, 18, 16, 15, 20, 18, 5, 11, 18,
    8, 28, 18, 18, 18, 18, 11, 15, 14, 17, 19, 30, 20, 20, 16, 12, 5, 12, 17,
];
#[rustfmt::skip]
const LATIN: [u8; 95] = [
    6, 14, 18, 0, 22, 0, 0, 0, 28, 0, 17, 0, 0, 29, 0, 15, 20, 0, 0,
    0, 17, 0, 6, 0, 0, 0, 17, 0, 0, 0, 14, 22, 23, 23, 23, 23, 23, 32,
    16, 17, 16, 17, 17, 12, 11, 16, 15, 22, 19, 20, 20, 20, 20, 20, 18, 20, 19,
    19, 19, 19, 22, 18, 19, 19, 19, 19, 19, 19, 19, 29, 14, 17, 16, 17, 17, 11,
    11, 16, 15, 18, 16, 18, 18, 18, 17, 18, 19, 18, 17, 17, 16, 17, 20, 18, 20,
];

fn glyph_width(c: char) -> Option<u32> {
    let width = match c {
        ' '..='~' => ASCII[c as usize - 0x20],
        '\u{a1}'..='\u{ff}' => LATIN[c as usize - 0xa1],
        'ı' => 5,
        'ł' => 10,
        'š' => 15,
        'ƒ' => 16,
        'Š' | 'ž' => 17,
        'Ž' | '€' => 18,
        'Ł' => 19,
        'Ÿ' => 22,
        'Œ' | 'œ' => 30,
        _ => 0,
    };
    (width > 0).then_some(u32::from(width))
}

fn width(text: &str) -> u32 {
    text.chars().map(|c| glyph_width(c).unwrap_or(0) + SPACING).sum()
}

/// Replaces what Frame cannot draw by something close, such as `s` for `ş`.
fn drawable(text: &str) -> String {
    let mut out = String::new();
    for c in text.nfc() {
        match c {
            _ if glyph_width(c).is_some() => out.push(c),
            '\u{2018}' | '\u{2019}' | '\u{2032}' => out.push('\''),
            '\u{201c}' | '\u{201d}' | '\u{201e}' | '\u{2033}' => out.push('"'),
            '\u{2010}'..='\u{2015}' | '\u{2212}' | '/' => out.push('-'),
            '\u{2026}' => out.push_str("..."),
            '\u{2022}' => out.push('·'),
            _ if c.is_whitespace() => out.push(' '),
            _ => {
                let plain: String =
                    std::iter::once(c).nfkd().filter(|d| glyph_width(*d).is_some()).collect();
                if !plain.is_empty() {
                    out.push_str(&plain);
                } else if !is_combining_mark(c) && !c.is_control() && c.is_alphanumeric() {
                    out.push('?');
                }
            }
        }
    }
    out
}

/// Lines no wider than `limit`. A word that is wider still is cut.
fn wrap(text: &str, limit: u32) -> Vec<String> {
    let mut lines = vec![];
    let mut line = String::new();
    for word in drawable(text).split_whitespace() {
        let joined = if line.is_empty() { word.to_string() } else { format!("{line} {word}") };
        if width(&joined) <= limit {
            line = joined;
            continue;
        }
        if !line.is_empty() {
            lines.push(std::mem::take(&mut line));
        }
        for c in word.chars() {
            line.push(c);
            if width(&line) > limit {
                line.pop();
                lines.push(std::mem::replace(&mut line, c.to_string()));
            }
        }
    }
    if !line.is_empty() {
        lines.push(line);
    }
    lines
}

fn text(text: impl Into<String>, x: u32, y: u32, color: FrameColor) -> FrameText {
    let text = text.into();
    FrameText { width: width(&text), text, x, y, color }
}

/// A page of a script, and how many words it holds.
#[derive(Clone, Debug, PartialEq, Eq, uniffi::Record)]
pub struct PrompterPage {
    pub page: FramePage,
    pub words: u32,
}

/// Lay out a script for reading. An empty line in the script starts a new paragraph.
#[uniffi::export]
pub fn prompter_pages(script: String) -> Vec<PrompterPage> {
    let mut pages: Vec<Vec<String>> = vec![];
    let mut current: Vec<String> = vec![];
    for paragraph in script.lines() {
        let lines = wrap(paragraph, WIDTH);
        // The gap between paragraphs, which is of no use at the top or the bottom of a page.
        if lines.is_empty() && !current.is_empty() && current.last().is_some_and(|l| !l.is_empty()) {
            current.push(String::new());
        }
        for line in lines {
            if current.len() >= PROMPTER_LINES {
                pages.push(std::mem::take(&mut current));
            }
            current.push(line);
        }
    }
    if current.iter().any(|l| !l.is_empty()) {
        pages.push(current);
    }
    let count = pages.len();
    pages
        .into_iter()
        .enumerate()
        .map(|(i, lines)| {
            let words = lines.iter().map(|l| l.split_whitespace().count() as u32).sum();
            let mut texts: Vec<_> = (0..)
                .zip(lines)
                .filter(|(_, line)| !line.is_empty())
                .map(|(row, line)| text(line, 1, 1 + row * LINE_HEIGHT, FrameColor::White))
                .collect();
            let number = format!("{} of {count}", i + 1);
            texts.push(text(&number, 1 + WIDTH - width(&number), FOOTER_Y, FrameColor::SkyBlue));
            PrompterPage { page: FramePage { texts, blocks: vec![] }, words }
        })
        .collect()
}

/// A short notice, such as "Finding a new route".
#[uniffi::export]
pub fn message_page(message: String) -> FramePage {
    let texts = (0..)
        .zip(wrap(&message, WIDTH).into_iter().take(PROMPTER_LINES))
        .map(|(row, line)| text(line, 1, 1 + row * LINE_HEIGHT, FrameColor::White))
        .collect();
    FramePage { texts, blocks: vec![] }
}

/// The next turn: an arrow, how far it is, what to do, and how far the whole way still is.
#[uniffi::export]
pub fn navigation_page(guidance: Guidance, metric: bool) -> FramePage {
    const BESIDE_ARROW: u32 = 130;
    let mut texts = vec![];
    let near = guidance.meters_to_turn < 15.0;
    let headline = match guidance.turn {
        Turn::Arrive if near => "Arrived".into(),
        _ if near => "Now".into(),
        _ => distance(guidance.meters_to_turn, metric),
    };
    texts.push(text(headline, BESIDE_ARROW, 25, FrameColor::Yellow));
    for (row, line) in (0..).zip(wrap(&guidance.instruction, WIDTH).into_iter().take(3)) {
        texts.push(text(line, 1, 125 + row * LINE_HEIGHT, FrameColor::White));
    }
    if guidance.meters_left >= 15.0 {
        let left = format!("{} to go", distance(guidance.meters_left, metric));
        texts.push(text(left, 1, FOOTER_Y, FrameColor::SkyBlue));
    }
    FramePage { texts, blocks: arrow(guidance.turn) }
}

/// Rounded to what is useful on foot, which also keeps the display from changing all the time.
#[uniffi::export]
pub fn distance(meters: f64, metric: bool) -> String {
    let step = |value: f64, step: f64| (value / step).round() * step;
    if metric {
        match meters {
            m if m < 100.0 => format!("{} m", step(m, 10.0)),
            m if m < 975.0 => format!("{} m", step(m, 50.0)),
            m => format!("{:.1} km", m / 1000.0),
        }
    } else {
        let feet = meters / 0.3048;
        match feet {
            f if f < 300.0 => format!("{} ft", step(f, 25.0)),
            f if f < 975.0 => format!("{} ft", step(f, 100.0)),
            f => format!("{:.1} mi", f / 5280.0),
        }
    }
}

/// Eight pixels to a cell. Turns to the right are the mirror image.
type Picture = [&'static str; 12];
#[rustfmt::skip]
const STRAIGHT: Picture = [
    ".....##.....",
    "....####....",
    "...######...",
    "..########..",
    ".##########.",
    "....####....",
    "....####....",
    "....####....",
    "....####....",
    "....####....",
    "....####....",
    "....####....",
];
#[rustfmt::skip]
const SLIGHT_LEFT: Picture = [
    "#######.....",
    "######......",
    "#####.......",
    "######......",
    "#######.....",
    "##.#####....",
    "#...####....",
    "....####....",
    "....####....",
    "....####....",
    "....####....",
    "....####....",
];
#[rustfmt::skip]
const LEFT: Picture = [
    "....#.......",
    "...##.......",
    "..###.......",
    ".###########",
    "############",
    "############",
    ".###########",
    "..###...####",
    "...##...####",
    "....#...####",
    "........####",
    "........####",
];
#[rustfmt::skip]
const SHARP_LEFT: Picture = [
    "........####",
    ".......#####",
    "......######",
    "#....#######",
    "##..########",
    "########.###",
    "#######..###",
    "######...###",
    "#######..###",
    "########.###",
    ".........###",
    ".........###",
];
#[rustfmt::skip]
const TURN_AROUND: Picture = [
    "...#######..",
    "..#########.",
    "..###...###.",
    "..###...###.",
    "..###...###.",
    "..###...###.",
    "#######.###.",
    ".#####..###.",
    "..###...###.",
    "...#....###.",
    "........###.",
    "........###.",
];
#[rustfmt::skip]
const ARRIVE: Picture = [
    "...######...",
    "..########..",
    ".##########.",
    ".###....###.",
    ".###....###.",
    ".###....###.",
    ".##########.",
    "..########..",
    "...######...",
    "....####....",
    ".....##.....",
    ".....##.....",
];

fn arrow(turn: Turn) -> Vec<FrameBlock> {
    const CELL: u32 = 8;
    let (picture, mirrored) = match turn {
        Turn::Straight => (&STRAIGHT, false),
        Turn::SlightLeft => (&SLIGHT_LEFT, false),
        Turn::Left => (&LEFT, false),
        Turn::SharpLeft => (&SHARP_LEFT, false),
        Turn::SlightRight => (&SLIGHT_LEFT, true),
        Turn::Right => (&LEFT, true),
        Turn::SharpRight => (&SHARP_LEFT, true),
        Turn::Around => (&TURN_AROUND, false),
        Turn::Arrive => (&ARRIVE, false),
    };
    let mut blocks: Vec<FrameBlock> = vec![];
    for (row, line) in (0..).zip(picture) {
        let cells: Vec<bool> = if mirrored {
            line.bytes().rev().map(|b| b == b'#').collect()
        } else {
            line.bytes().map(|b| b == b'#').collect()
        };
        let y = 1 + row * CELL;
        let mut column = 0;
        for run in cells.chunk_by(|a, b| a == b) {
            let (x, width) = (1 + column * CELL, run.len() as u32 * CELL);
            column += run.len() as u32;
            if !run[0] {
                continue;
            }
            match blocks.iter_mut().find(|b| b.x == x && b.width == width && b.y + b.height == y) {
                Some(above) => above.height += CELL,
                None => blocks.push(FrameBlock { x, y, width, height: CELL }),
            }
        }
    }
    blocks
}

/// What a program answers once it has run. Send the next one after that: Frame can lose a program
/// that arrives while it is still busy with another.
#[uniffi::export]
pub fn frame_done() -> String {
    "done".into()
}

const FINISH: &str = "print('done')";
/// How a tap on the glasses arrives, after the byte that marks data.
const SETUP: [&str; 2] = [
    "frame.imu.tap_callback(function()frame.bluetooth.send('\\x01T')end)",
    "function R(x,y,w,h)frame.display.bitmap(x,y,w,2,0,string.rep('\\xFF',w//8*h))end",
];

/// Prepares Frame after connecting: taps are reported, and arrows can be drawn.
#[uniffi::export]
pub fn frame_setup(max_length: u32) -> Vec<String> {
    pack(SETUP.map(String::from), max_length)
}

/// True for the notification that says the glasses were tapped.
#[uniffi::export]
pub fn is_frame_tap(notification: Vec<u8>) -> bool {
    notification == [1, b'T']
}

/// The programs that show a page, each short enough for one Bluetooth packet.
#[uniffi::export]
pub fn frame_programs(page: FramePage, max_length: u32) -> Vec<String> {
    let mut statements: Vec<String> =
        page.blocks.iter().map(|b| format!("R({},{},{},{})", b.x, b.y, b.width, b.height)).collect();
    for line in &page.texts {
        let options = match line.color {
            FrameColor::White => "",
            FrameColor::Yellow => ",{color='YELLOW'}",
            FrameColor::SkyBlue => ",{color='SKYBLUE'}",
        };
        let draw = |what: &str| format!("frame.display.text({what},{},{}{options})", line.x, line.y);
        let whole = draw(&quoted(&line.text));
        if whole.len() + FINISH.len() < max_length as usize {
            statements.push(whole);
            continue;
        }
        // Too long for one packet, so it is put together on the glasses.
        statements.push("T=''".into());
        let letters: Vec<char> = line.text.chars().collect();
        statements.extend(letters.chunks(12).map(|c| format!("T=T..{}", quoted(&c.iter().collect::<String>()))));
        statements.push(draw("T"));
    }
    if page.texts.is_empty() && page.blocks.is_empty() {
        // An empty buffer is not shown, so draw a space.
        statements.push("frame.display.text(' ',1,1)".into());
    }
    statements.push("frame.display.show()".into());
    pack(statements, max_length)
}

/// A Lua string. Line breaks never get here, see [`drawable`].
fn quoted(text: &str) -> String {
    format!("'{}'", text.replace('\\', "\\\\").replace('\'', "\\'"))
}

/// As many statements in each program as fit.
fn pack(statements: impl IntoIterator<Item = String>, max_length: u32) -> Vec<String> {
    let mut programs = vec![];
    let mut program = String::new();
    for statement in statements {
        if !program.is_empty()
            && program.len() + statement.len() + 1 + FINISH.len() > max_length as usize
        {
            programs.push(std::mem::take(&mut program) + FINISH);
        }
        program += &statement;
        program.push(';');
    }
    if !program.is_empty() {
        programs.push(program + FINISH);
    }
    programs
}

#[cfg(test)]
mod tests {
    use super::*;

    fn lines(page: &FramePage) -> Vec<&str> {
        page.texts.iter().map(|t| t.text.as_str()).collect()
    }

    #[test]
    fn keeps_to_what_frame_can_draw() {
        assert_eq!(drawable("“It’s” 3/4 – ok…"), "\"It's\" 3-4 - ok...");
        assert_eq!(drawable("Rüzgâr, İğneada şöyle ışık"), "Rüzgâr, Igneada söyle isik".replace("isik", "ısık"));
        // The same letter typed as two characters.
        assert_eq!(drawable("u\u{308}"), "ü");
        assert_eq!(drawable("ok 👍 日"), "ok  ?");
    }

    #[test]
    fn wraps_between_words() {
        let lines = wrap(&"The quick brown fox jumps over the lazy dog. ".repeat(4), WIDTH);
        assert!(lines.len() > 4);
        assert!(lines.iter().all(|l| width(l) <= WIDTH && width(l) > WIDTH / 2 || l == lines.last().unwrap()));
        assert_eq!(lines.join(" "), "The quick brown fox jumps over the lazy dog. ".repeat(4).trim());
        let long = "a".repeat(100);
        assert_eq!(wrap(&long, WIDTH).concat(), long);
    }

    #[test]
    fn makes_pages_of_a_script() {
        let pages = prompter_pages("Hello everyone.\n\n\n\nOne\nTwo\nThree\n\nFour\n\n".into());
        assert_eq!(pages.len(), 2);
        assert_eq!(lines(&pages[0].page), ["Hello everyone.", "One", "Two", "Three", "1 of 2"]);
        assert_eq!(pages[0].page.texts[1].y, 121, "a gap between the paragraphs");
        assert_eq!(pages[0].words, 5);
        assert_eq!(lines(&pages[1].page), ["Four", "2 of 2"]);
        assert_eq!(pages[1].page.texts[0].y, 1);
        assert!(prompter_pages(" \n\n".into()).is_empty());
    }

    #[test]
    fn programs_fit_into_packets() {
        let script = "It's a \"test\" with a back\\slash and quite a few words in it. ".repeat(6);
        let page = prompter_pages(script).remove(0).page;
        for max_length in [80, 100, 182, 244] {
            let programs = frame_programs(page.clone(), max_length);
            assert!(programs.iter().all(|p| p.len() <= max_length as usize), "{programs:#?}");
            assert!(programs.iter().all(|p| p.ends_with(FINISH)));
            assert_eq!(programs.concat().matches("show()").count(), 1);
        }
        assert!(frame_setup(100).iter().all(|p| p.len() <= 100));
        assert_eq!(frame_programs(FramePage::default(), 200).len(), 1);
    }

    #[test]
    fn shows_the_next_turn() {
        let guidance = Guidance {
            instruction: "Turn left onto Long Winding Road of the Old Town".into(),
            turn: Turn::Left,
            meters_to_turn: 118.0,
            meters_left: 1240.0,
            off_route: false,
            arrived: false,
        };
        let page = navigation_page(guidance.clone(), true);
        assert_eq!(page.texts[0].text, "100 m");
        assert_eq!(lines(&page).last(), Some(&"1.2 km to go"));
        assert!(page.blocks.iter().all(|b| b.width % 8 == 0 && b.x + b.width <= 97 && b.y + b.height <= 97));
        let page = navigation_page(Guidance { meters_to_turn: 5.0, ..guidance }, false);
        assert_eq!(page.texts[0].text, "Now");
        assert_eq!(lines(&page).last(), Some(&"0.8 mi to go"));
    }

    #[test]
    fn right_mirrors_left() {
        let area = |t| arrow(t).iter().map(|b| b.width * b.height).sum::<u32>();
        assert_eq!(area(Turn::Left), area(Turn::Right));
        assert_ne!(arrow(Turn::Left), arrow(Turn::Right));
    }
}
