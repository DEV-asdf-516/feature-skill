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

/// Runs page.js, the shipped shared.js and app.js and one scenario file with the JavaScript engine of macOS.
fn scenarios(file: &str) {
    run_scripts(&["page.js"], &["shared.js", "app.js"], file);
}

/// Like `scenarios` for the page of the phone, which phone-page.js names.
fn phone_scenarios(file: &str) {
    let shipped = ["shared.js", "mobile/mobile.js"];
    run_scripts(&["phone-page.js", "page.js"], &shipped, file);
}

fn run_scripts(setup: &[&str], shipped: &[&str], file: &str) {
    let tests = Path::new(MANIFEST).join("tests/ui");
    let out = Command::new(JSC)
        .current_dir(Path::new(MANIFEST).join("../ui"))
        .args(setup.iter().map(|script| tests.join(script)))
        .args(shipped)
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
fn the_phone_list_its_rows_and_details_follow_the_scenarios() {
    phone_scenarios("phone-list.js");
}

#[test]
fn the_phone_connection_and_refresh_follow_the_scenarios() {
    phone_scenarios("phone-connection.js");
}

#[test]
fn the_phone_style_has_touch_heights_and_never_scrolls_sideways() {
    let style = ui("mobile/mobile.css");
    assert!(style.contains("\nsummary,button{min-height:44px}"));
    assert!(style.contains("\nbody{overflow-x:hidden;overflow-y:auto}"));
    let both = ui("style.css") + &style;
    // No other rule lowers the height of a control.
    let heights = both.split("min-height:").skip(1);
    let rules = both.split('}').filter(|r| r.contains("min-height:"));
    for (rule, height) in rules.zip(heights) {
        let selector = rule.split('{').next().unwrap().trim();
        if selector.contains("summary") || selector.contains("button") {
            let height = height.split(['p', ';', '}']).next().unwrap();
            assert!(height.parse::<u32>().unwrap() >= 44, "{rule}");
        }
    }
    for declaration in style.split(['{', ';', '}']) {
        let fixed = declaration
            .strip_prefix("width:")
            .or(declaration.strip_prefix("min-width:"))
            .and_then(|v| v.strip_suffix("px"));
        if let Some(width) = fixed {
            assert!(width.parse::<u32>().unwrap() <= 360, "{declaration}");
        }
    }
    for wrapped in [
        ".feature,.project{white-space:normal",
        ".event{white-space:normal",
    ] {
        assert!(style.contains(wrapped), "{wrapped}");
    }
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
    for file in ["shared.js", "app.js", "mobile/mobile.js"] {
        let script = ui(file);
        for sink in [
            "innerHTML",
            "outerHTML",
            "insertAdjacentHTML",
            "document.write",
            "eval(",
            "new Function",
            "createContextualFragment",
        ] {
            assert!(!script.contains(sink), "{file} uses {sink}");
        }
        assert!(script.contains("textContent"));
        assert!(!script.contains("XMLHttpRequest"));
    }
    for file in ["shared.js", "app.js"] {
        let script = ui(file);
        assert!(!script.contains("fetch(") && !script.contains("EventSource"));
    }
    for file in ["shared.js", "mobile/mobile.js"] {
        let script = ui(file);
        for bridge in ["__TAURI__", "invoke(", "listen("] {
            assert!(!script.contains(bridge), "{file} uses {bridge}");
        }
        for kept in [
            "serviceWorker",
            "localStorage",
            "sessionStorage",
            "indexedDB",
            "caches",
            "cookie",
        ] {
            assert!(!script.contains(kept), "{file} uses {kept}");
        }
    }
    // The phone asks only the API of its own origin.
    let phone = ui("mobile/mobile.js");
    assert_eq!(phone.matches("fetch(").count(), 1);
    assert!(phone.contains("await fetch(path, "));
    for call in ["EventSource(", ".request("] {
        for path in phone.split(call).skip(1) {
            let path = path.trim_start_matches(['\'', '`']);
            assert!(path.starts_with("/api/"), "{call}{path:.40}");
        }
    }
    let script = ui("app.js");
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
}

#[test]
fn the_page_loads_only_local_files_under_a_strict_csp() {
    let page = ui("index.html");
    assert!(page.contains("<script src=\"shared.js\"></script>\n<script src=\"app.js\"></script>"));
    assert_eq!(
        page.matches("<script").count(),
        2,
        "inline scripts are not allowed"
    );
    // The policy of the phone page allows no inline script or style.
    let phone = ui("mobile/index.html");
    assert_eq!(phone.matches("<script src=\"/assets/").count(), 2);
    assert_eq!(phone.matches("<script").count(), 2);
    assert!(!phone.contains("<style") && !phone.contains("style=") && !phone.contains(" on"));
    let without_namespace = page.replace("http://www.w3.org/2000/svg", "");
    for text in [
        &without_namespace,
        &ui("shared.js").replace("http://www.w3.org/2000/svg", ""),
        &ui("app.js").replace("http://www.w3.org/2000/svg", ""),
        &ui("style.css"),
        &phone.replace("http://www.w3.org/2000/svg", ""),
        &ui("mobile/mobile.js"),
        &ui("mobile/mobile.css"),
        &ui("mobile/manifest.webmanifest"),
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
    let joined = |files: &[&str]| files.iter().map(|f| ui(f)).collect::<Vec<_>>().join("\n");
    let popover = joined(&["index.html", "shared.js", "app.js", "style.css"]);
    let phone_script = ui("mobile/mobile.js");
    let phone = joined(&[
        "mobile/index.html",
        "mobile/mobile.css",
        "mobile/manifest.webmanifest",
    ]);
    let all = [popover.as_str(), &phone_script, &phone].join("\n");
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
    // Only two state texts of the phone have one.
    assert!(
        !popover.contains('·') && !phone.contains('·'),
        "middle-dot joined text"
    );
    assert_eq!(phone_script.matches('·').count(), 2);
    assert!(phone_script.contains("연결 끊김 · ") && phone_script.contains("갱신 지연 · "));
}
