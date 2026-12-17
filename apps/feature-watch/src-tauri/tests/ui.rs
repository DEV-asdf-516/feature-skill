use std::fs;
use std::path::Path;

use serde_json::Value;

const MANIFEST: &str = env!("CARGO_MANIFEST_DIR");

fn ui(file: &str) -> String {
    fs::read_to_string(Path::new(MANIFEST).join("../ui").join(file)).unwrap()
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
                "list_projects",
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
