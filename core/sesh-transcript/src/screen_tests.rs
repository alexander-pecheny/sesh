//! Screens captured from Claude Code 2.1.288 to 2.1.293 with `sesh-mux pane read --format ansi`,
//! on the Mac (`⏺`) and on Linux (`●`).

use super::*;

fn screen(name: &str) -> String {
    std::fs::read_to_string(format!("{}/tests/screens/{name}.ansi", env!("CARGO_MANIFEST_DIR"))).unwrap()
}

fn view(name: &str) -> View {
    View::read(&screen(name)).unwrap()
}

fn replies(view: &View) -> Vec<String> {
    view.blocks
        .iter()
        .filter(|block| block.kind == Kind::Reply && !block.cut)
        .map(|block| markdown(&block.rows, view.width).0)
        .collect()
}

const ABOUT: &str = "**About calc.py**\n\n**calc.py** is an untracked file in this repository, next to a README.md. I have not opened it yet, so I can say only what its name suggests: a small `calc` module of arithmetic helpers. The [Python docs](about:blank) describe the conventions I will follow when I extend it.\n\nThree things matter before I change it:\n\n- The file has never been committed, so git holds no earlier copy.\n- Any new function should match the style already in the file.\n- The edit should touch nothing but the new function.\n\nThe plan has three steps:\n\n1. Run a six-second shell command.\n2. Read the file.\n3. Add `sub(a, b)` with Edit.";

#[test]
fn a_reply_reads_back_as_the_markdown_claude_wrote() {
    let inline = view("inline");
    assert_eq!(
        replies(&inline)[1],
        "Inline: **bold**, *italic*, ***both***, `code`, ~~struck~~, [a link](about:blank), https://example.org/x, snake_case_name, 2 \\* 3 \\* 4, a_b_c.\n\n```\nplain text code\n  indented line\n```\n\n```bash\necho hi | grep h\n```\n\n1. First item\n2. Second item\n   1. Nested step one\n   2. Nested step two\n   - Nested bullet\n3. Third item\n\nLast line."
    );
    assert_eq!(replies(&view("streaming"))[0], ABOUT);
}

#[test]
fn headings_tables_and_wrapped_lines_read_back() {
    let running = view("running");
    assert_eq!(
        replies(&running)[0],
        "# Heading one\n\n**Heading two**\n\n**Heading three**\n\n**A whole bold line**\n\n**Heading four**\n\nPlain *italic* end."
    );
    let table = view("table");
    assert_eq!(
        replies(&table)[0],
        "| Function | Operation |\n|---|---|\n| `add(a, b)` | Returns the sum of a and b |\n| `mul(a, b)` | Returns the product of a and b |\n| `sub(a, b)` | Returns a minus b |\n\nThe file now holds three functions, with `sub` added at the end."
    );
    let linux = view("background");
    assert_eq!(
        replies(&linux)[0],
        "Building has started on both: one agent on `chgksuite` and one on `dopesuite`, working in parallel against the same database schema. I'll report when both pull requests are open."
    );
}

#[test]
fn the_status_is_the_spinner_line_and_never_a_finished_turn() {
    assert_eq!(view("streaming").status(), "Newspapering… (5s · ↓ 489 tokens)");
    assert_eq!(view("background").status(), "Waiting for 2 background agents to finish");
    assert_eq!(view("table").status(), "");
    assert_eq!(view("long-prompt").status(), "");
    assert!(View::read("no prompt box here").is_none());
}

#[test]
fn chrome_notices_and_the_footer_are_never_replies() {
    let linux = view("background");
    let texts: Vec<String> = linux.blocks.iter().flat_map(|block| block.rows.iter().map(Row::text)).collect();
    assert!(!texts.iter().any(|text| text.contains("Update installed") || text.contains("◯ fork")));
    let kinds: Vec<Kind> = linux.blocks.iter().filter(|block| !block.cut).map(|block| block.kind).collect();
    assert_eq!(kinds, [Kind::Other, Kind::User, Kind::Tool, Kind::Reply]);
    for name in ["agent", "before-redraw"] {
        for block in view(name).blocks.iter().filter(|block| block.kind == Kind::Reply) {
            let text = markdown(&block.rows, 119).0;
            assert!(!text.contains('⎿') && !text.contains("Searched") && !text.contains("finished"), "{text}");
        }
    }
}

#[test]
fn a_screen_scrolled_up_shows_nothing_new() {
    let pill = "\x1b[48;2;55;55;55m Jump to bottom (ctrl+End) ↓ \x1b[0m";
    assert!(View::read(&screen("streaming").replace("I have not opened it yet", pill)).is_none());
    let unread = "\x1b[48;2;55;55;55m 2 new messages ↓ \x1b[0m";
    assert!(View::read(&screen("streaming").replace("I have not opened it yet", unread)).is_none());
    assert!(View::read(&screen("streaming").replace("I have not opened it yet", "Jump to bottom ↓")).is_some());
}

#[test]
fn a_running_command_reads_without_its_timer() {
    let running = view("running");
    let tool = running.blocks.iter().find(|block| block.kind == Kind::Tool).unwrap();
    assert_eq!(command(tool, running.width), Some(("sleep 4; ls".to_string(), None)));
}

#[test]
fn claude_wraps_its_markdown_so_marks_count_toward_the_width() {
    let streaming = view("link-streaming");
    let replies = replies(&streaming);
    assert_eq!(replies[0], "Floating point sacrifices exactness for huge range (0.1 isn't stored exactly), but IEEE 754 hardware support makes it fast—decimal types are worth the tradeoff mainly for money calculations.", "the grey label goes");
    let slide = replies.iter().find(|reply| reply.starts_with("The slide rule")).unwrap();
    assert!(!slide.contains('\n'), "{slide}");
    assert!(slide.contains("**William Oughtred** set two such scales"));
}

#[test]
fn a_code_block_with_blank_lines_stays_one_block() {
    let code = view("code");
    let block = code.blocks.iter().find(|block| block.kind == Kind::Reply).unwrap();
    let text = markdown(&block.rows, code.width).0;
    assert_eq!(text.matches("```").count(), 2, "{text}");
    assert!(text.contains("```python\nclass Table:\n    def __init__(self, size=8):"), "{text}");
    assert!(text.contains("\n\n    def put(self, key, value):") && text.contains("\n\n    def get(self, key):"), "{text}");
}

#[test]
fn a_menu_in_place_of_the_prompt_box_leaves_the_conversation_above_it() {
    let question = view("question");
    let reply = replies(&question).pop().unwrap();
    assert!(reply.starts_with("Colour theory holds") && reply.ends_with("make the sharpest contrast."), "{reply}");
    assert!(!question.blocks.iter().any(|block| block.rows.iter().any(|row| row.text().contains("Warm"))));
    let permission = view("permission");
    let kinds: Vec<Kind> = permission.blocks.iter().map(|block| block.kind).collect();
    assert_eq!(kinds[kinds.len() - 2..], [Kind::Reply, Kind::Tool]);
    let tool = permission.blocks.last().unwrap();
    let described = Some("Creating empty file perm-test.txt and printing confirmation".to_string());
    assert_eq!(command(tool, permission.width), Some(("touch perm-test.txt && echo made".to_string(), described)));
}

#[test]
fn code_that_starts_with_a_dim_keyword_stays_in_its_reply() {
    let code = view("dim-code");
    let reply = code.blocks.iter().rev().find(|block| block.kind == Kind::Reply).unwrap();
    let text = markdown(&reply.rows, code.width).0;
    assert!(text.contains("The rules fit in a few lines of C:\n\n```c\nvoid on_ack(struct tcp *t) {\n    if (t->cwnd < t->ssthresh)"), "{text}");
}

#[test]
fn a_link_wrapped_across_rows_keeps_one_space() {
    let rows = rows("\x1b[38;2;255;255;255m⏺ \x1b[0mThe \x1b[38;5;12mLLVM \x1b[0m\n  \x1b[38;5;12mdocumentation\x1b[0m describes it.");
    assert_eq!(markdown(&rows, 119).0, "The [LLVM documentation](about:blank) describes it.");
}

#[test]
fn a_numbered_heading_is_not_a_list_item() {
    let rows = rows("\x1b[38;2;255;255;255m⏺ \x1b[0m\x1b[1m2. Setup\x1b[0m\n\n  1. Install it.");
    assert_eq!(markdown(&rows, 119).0, "**2. Setup**\n\n1. Install it.");
}

#[test]
fn a_menu_no_hook_reported_is_read_off_the_screen() {
    let screen = "⏺ Bash(rm -rf build)\n\n────────────────────────────────\n Bash command\n\n   rm -rf build\n   Remove the build folder\n\n This command was flagged for review.\n Do you want to proceed?\n ❯ 1. Yes\n   2. No, and tell Claude what to do differently (esc)\n\n Esc to cancel · Tab to amend\n";
    let menu = Menu::read(screen).unwrap();
    assert_eq!(menu.title, "Bash command\nrm -rf build\nRemove the build folder\nThis command was flagged for review.\nDo you want to proceed?");
    assert_eq!(menu.options, vec![("1".into(), "Yes".into()), ("2".into(), "No, and tell Claude what to do differently (esc)".into())]);
    assert_eq!(Menu::read("────────────────\n❯ \n────────────────\n"), None);
}

#[test]
fn a_menu_with_no_numbers_is_picked_by_moving_the_pointer() {
    let screen = "\n────────────────────────────────\n Accessing workspace:\n\n /tmp/new\n\n Security guide\n\n ❯ No, exit\n   Yes, I trust this folder\n\n Enter to confirm · Esc to cancel\n";
    let menu = Menu::read(screen).unwrap();
    assert_eq!(menu.title, "Accessing workspace:\n/tmp/new\nSecurity guide");
    assert_eq!(menu.options, vec![("enter".into(), "No, exit".into()), ("down enter".into(), "Yes, I trust this folder".into())]);
    let moved = screen.replace(" ❯ No, exit\n   Yes", "   No, exit\n ❯ Yes");
    assert_eq!(Menu::read(&moved).unwrap().options[0].0, "up enter");
}

#[test]
fn a_bracket_after_non_ascii_text_is_escaped_without_a_panic() {
    assert_eq!(escape("«цитата» [ссылка](x)"), "«цитата» \\[ссылка](x)");
    assert_eq!(escape("«цитата» [нет]"), "«цитата» [нет]");
}

/// Captured from Claude Code 2.1.319 on Linux with no login, 80 columns wide.
const LOGIN_LINK: &str = " Browser didn't open? Use the url below to sign in (c to copy)\nhttps://claude.com/cai/oauth/authorize?code=true&client_id=9d1c250a-e61b-44d9-88\ned-5944d1962f5e&response_type=code&state=-MVgqzzuS1OktRmSVDcP19sbpTY6-olGjZo\n\n Paste code here if prompted >\n";

#[test]
fn a_sign_in_link_is_joined_back_from_the_rows_claude_broke_it_into() {
    let link = "https://claude.com/cai/oauth/authorize?code=true&client_id=9d1c250a-e61b-44d9-88ed-5944d1962f5e&response_type=code&state=-MVgqzzuS1OktRmSVDcP19sbpTY6-olGjZo";
    assert_eq!(Login::read(LOGIN_LINK), Some(Login::Link(link.into())));
    assert_eq!(Login::read(&LOGIN_LINK.replace("\n\n", "\n")), Some(Login::Link(link.into())));
    let hinted = LOGIN_LINK.replace("\n\n", "\n\n Hold Shift (Option in iTerm2, Fn in Terminal.app) while selecting to use your terminal's native copy\n\n");
    assert_eq!(Login::read(&hinted), Some(Login::Link(link.into())), "a wide screen's hint below the link stays out of it");
}

#[test]
fn the_login_method_menu_is_read_without_a_rule_above_it() {
    let screen = ".......█ █   █ █......\n Claude Code can be used with your Claude subscription or billed based on API\n usage through your Console account.\n\n Select login method:\n\n ❯ 1. Claude account with subscription · Individual, Team, or Enterprise\n\n   2. Anthropic Console account · API usage billing\n\n   3. 3rd-party platform · Amazon Bedrock, Microsoft Foundry, Google Vertex AI\n";
    let Some(Login::Method(menu)) = Login::read(screen) else { panic!("no menu") };
    assert_eq!(menu.title, "Select login method");
    assert_eq!(menu.options[0], ("1".into(), "Claude account with subscription · Individual, Team, or Enterprise".into()));
    assert_eq!(menu.options.len(), 3);
    assert_eq!(Login::read("────────────────\n❯ \n────────────────\n"), None);
}

/// Claude Code 2.1.322 on a phone-width pane drops the blank rows and wraps long options.
#[test]
fn a_login_method_that_wraps_stays_one_option() {
    let screen = " Welcome to Claude Code v2.1.322\n\n Select login method:\n\n ❯ 1. Claude account with subscription · Individual,\n      Team, or Enterprise\n   2. Anthropic Console account · API usage billing\n   3. 3rd-party platform · Amazon Bedrock, Microsoft\n      Foundry, Google Vertex AI\n\n";
    let Some(Login::Method(menu)) = Login::read(screen) else { panic!("no menu") };
    assert_eq!(menu.options[0].1, "Claude account with subscription · Individual, Team, or Enterprise");
    assert_eq!(menu.options[2].1, "3rd-party platform · Amazon Bedrock, Microsoft Foundry, Google Vertex AI");
}

#[test]
fn a_bracket_after_cyrillic_text_is_escaped_without_panicking() {
    assert_eq!(escape("«Привет» [ссылка](x) и [нет"), "«Привет» \\[ссылка](x) и [нет");
}

#[test]
fn a_session_whose_sign_in_expired_asks_to_sign_in() {
    let screen = " ▐▛███▛█   Claude Code v2.1.321\n❯ Приветик\n● Login expired · Please run /login\n✻ Brewed for 0s · done 6:55 PM\n❯ /login\n  ⎿  Login interrupted\n                    Not logged in · Run /login · ✔ Update installed · Restart to update\n────\n❯ \n────\n  ⏵⏵ bypass permissions on (shift+tab to cycle)\n";
    assert_eq!(Login::read(screen), Some(Login::Expired));
    assert_eq!(Login::read(" Not logged in · Run /login\n Select login method:\n ❯ 1. Claude account\n   2. Console\n").map(|login| matches!(login, Login::Method(_))), Some(true), "the menu /login opens wins");
}

#[test]
fn a_running_tool_stays_a_tool_while_its_marker_blinks_off() {
    let grey = "\x1b[38;2;153;153;153m";
    for gap in [format!("{grey}  "), format!(" {grey} "), "  ".to_string()] {
        let ansi = screen("streaming").replace(&format!("{grey}  \x1b[0mRunning"), &format!("{gap}\x1b[0mRunning"));
        let view = View::read(&ansi).unwrap();
        let header = view.blocks.iter().find(|block| block.rows.iter().any(|row| row.text().contains("Running 1 shell command"))).unwrap();
        assert_eq!(header.kind, Kind::Tool, "{gap:?}");
    }
}

#[test]
fn a_running_search_header_is_a_tool_with_its_marker_on_or_off() {
    let grey = "\x1b[38;2;168;168;168m";
    let header = "Searching for \x1b[0m\x1b[1m1 \x1b[0mpattern, running \x1b[0m\x1b[1m1 \x1b[0mshell command…";
    for lead in [format!("{grey}●\x1b[0m "), "  ".to_string()] {
        let ansi = screen("streaming").replace("\x1b[0m\x1b[38;2;153;153;153m  \x1b[0mRunning \x1b[0m\x1b[1m1 \x1b[0mshell command…", &format!("\x1b[0m{lead}{header}"));
        let view = View::read(&ansi).unwrap();
        let block = view.blocks.iter().find(|block| block.rows.iter().any(|row| row.text().contains("Searching for 1"))).unwrap();
        assert_eq!(block.kind, Kind::Tool, "{lead:?}");
    }
}
