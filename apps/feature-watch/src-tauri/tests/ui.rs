use std::fs;
use std::path::Path;
use std::process::Command;

use serde_json::Value;

const MANIFEST: &str = env!("CARGO_MANIFEST_DIR");
const JSC: &str =
    "/System/Library/Frameworks/JavaScriptCore.framework/Versions/Current/Helpers/jsc";

fn ui(file: &str) -> String {
    fs::read_to_string(Path::new(MANIFEST).join("../ui").join(file)).unwrap()
}

/// Runs page.js, the shipped app.js and one scenario file with the JavaScript engine of macOS.
fn scenarios(file: &str) {
    let tests = Path::new(MANIFEST).join("tests/ui");
    let out = Command::new(JSC)
        .current_dir(Path::new(MANIFEST).join("../ui"))
        .arg(tests.join("page.js"))
        .arg("app.js")
        .arg(tests.join(file))
        .output()
        .unwrap_or_else(|e| panic!("cannot run {JSC}: {e}"));
    let text = String::from_utf8_lossy(&out.stdout);
    assert!(
        out.status.success() && text.lines().last() == Some("SCENARIOS PASSED"),
        "{file}\n{text}{}",
        String::from_utf8_lossy(&out.stderr)
    );
}

#[test]
fn the_add_flow_and_its_toast_follow_the_scenarios() {
    scenarios("add-flow.js");
}

#[test]
fn the_connect_area_and_the_project_rows_follow_the_scenarios() {
    scenarios("connect-area.js");
}

#[test]
fn the_connect_area_has_one_layout_and_only_the_project_rows_scroll() {
    let style = ui("style.css");
    let rule = |selector: &str| {
        let line = style
            .lines()
            .find(|l| l.starts_with(&format!("{selector}{{")));
        line.unwrap_or_else(|| panic!("no rule {selector}"))
    };
    assert_eq!(
        rule(".blank"),
        ".blank{padding:34px var(--inset) 44px;text-align:center;display:grid;justify-items:center;gap:9px}"
    );
    // The project screen adds no padding or size of its own to the area.
    assert_eq!(
        rule("#projects"),
        "#projects{display:flex;flex-direction:column}"
    );
    assert_eq!(rule("#projects>.blank"), "#projects>.blank{flex:none}");
    assert_eq!(style.matches("#projects").count(), 3);
    assert_eq!(rule("#list,.folders"), "#list,.folders{overflow:auto}");
    let folders = rule(".folders");
    assert!(folders.contains("flex:1;min-height:0") && folders.contains("border-top:1px solid"));
    // The path column shrinks and wraps, so the button keeps its place on the right.
    let folder = rule(".folder");
    assert!(folder.contains("grid-template-columns:minmax(0,1fr) auto"));
    assert!(folder.contains("overflow-wrap:anywhere"));
    assert!(rule(".folder .path").contains("-webkit-user-select:text"));
}

#[test]
fn the_toast_sits_between_the_screens_and_the_status_bar_and_takes_its_own_height() {
    let page = ui("index.html");
    let at = |text: &str| page.find(text).unwrap_or_else(|| panic!("{text}"));
    assert!(at("id=\"list\"") < at("id=\"projects\""));
    assert!(at("id=\"projects\"") < at("id=\"projectToast\""));
    assert!(at("id=\"projectToast\"") < at("<footer"));
    let style = ui("style.css");
    assert!(style.contains(".pop{height:100%;display:flex;flex-direction:column"));
    assert!(style.contains(".toast{flex:none;"));
}

#[test]
fn dynamic_text_goes_only_through_text_content() {
    let script = ui("app.js");
    for sink in [
        "innerHTML",
        "outerHTML",
        "insertAdjacentHTML",
        "document.write",
        "eval(",
        "new Function",
        "createContextualFragment",
    ] {
        assert!(!script.contains(sink), "app.js uses {sink}");
    }
    assert!(script.contains("textContent"));
    // Data comes only from the app commands and the snapshot event.
    for line in script.lines().filter(|l| l.contains("invoke(")) {
        assert!(
            [
                "get_snapshot",
                "get_detail",
                "read_log",
                "add_project",
                "disconnect_project",
                "hide_popover"
            ]
            .iter()
            .any(|c| line.contains(&format!("'{c}'"))),
            "{line}"
        );
    }
    assert!(!script.contains("fetch(") && !script.contains("XMLHttpRequest"));
}

#[test]
fn the_page_loads_only_local_files_under_a_strict_csp() {
    let page = ui("index.html");
    assert!(page.contains(r#"<script src="app.js"></script>"#));
    assert_eq!(
        page.matches("<script").count(),
        1,
        "inline scripts are not allowed"
    );
    let without_namespace = page.replace("http://www.w3.org/2000/svg", "");
    for text in [
        &without_namespace,
        &ui("app.js").replace("http://www.w3.org/2000/svg", ""),
        &ui("style.css"),
    ] {
        assert!(!text.contains("http:") && !text.contains("https:") && !text.contains("//cdn"));
        assert!(!text.contains("@import") && !text.contains("url("));
    }
    let conf: Value = serde_json::from_str(
        &fs::read_to_string(Path::new(MANIFEST).join("tauri.conf.json")).unwrap(),
    )
    .unwrap();
    let csp = conf["app"]["security"]["csp"].as_str().unwrap();
    assert!(csp.starts_with("default-src 'self'"));
    assert!(!csp.contains("http") && !csp.contains('*') && !csp.contains("unsafe-eval"));
}

#[test]
fn no_reference_only_controls_or_sample_data_are_shipped() {
    let all = ["index.html", "app.js", "style.css"]
        .iter()
        .map(|f| ui(f))
        .collect::<Vec<_>>()
        .join("\n");
    for mock in [
        "id=\"controls\"",
        "id=\"scene\"",
        "id=\"theme\"",
        "class=\"menubar\"",
        "id=\"tray\"",
        "i-wifi",
        "i-battery",
        "assignScene",
        "디자인 확인용",
        "data-theme",
        "contract-change",
        "raw-sql",
        "smoke-speedup",
        "diag-v2",
        "pb-query",
        "sollink-kb",
        "~/Desktop/project",
        "aee2352",
        "$18.62",
        "오전 10:14",
    ] {
        assert!(!all.contains(mock), "reference-only text {mock}");
    }
    // The header has the symbol, the title and the projects button only.
    let page = ui("index.html");
    let header = &page[page.find("<header").unwrap()..page.find("</header>").unwrap()];
    assert_eq!(header.matches("<button").count(), 1);
    assert!(header.contains("Feature Watch") && header.contains("프로젝트"));
    assert!(!all.contains('·'), "middle-dot joined text");
}
