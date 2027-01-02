//! Checks theme sources as the market does and writes both resolved looks.
//! usage: theme_cards <folder with *.json> <output file>
use keytao_theme::{editor::resolve_theme_editor_preview, share, source::parse_theme_source_json};
use std::{env, fs};
fn main() {
    let args: Vec<_> = env::args().collect();
    let mut out = serde_json::Map::new();
    let mut files: Vec<_> = fs::read_dir(&args[1]).unwrap().map(|f| f.unwrap().path()).collect();
    files.sort();
    for file in files {
        let text = fs::read_to_string(&file).unwrap();
        let source = parse_theme_source_json(&text).unwrap();
        let shared = share::encode_theme_share(&source).unwrap();
        let back = share::decode_theme_share(&shared).unwrap();
        let same = share::canonical_source_json(&source).unwrap() == share::canonical_source_json(&back).unwrap();
        println!("{} share={}B same={same} report={:?}", source.id(), shared.len(), source.report);
        let look = |dark| serde_json::from_str::<serde_json::Value>(&resolve_theme_editor_preview(&text, dark).unwrap()).unwrap();
        out.insert(source.id().to_owned(), serde_json::json!({"name": source.name(), "source": source.value(), "light": look(false), "dark": look(true)}));
    }
    fs::write(&args[2], serde_json::to_string(&out).unwrap()).unwrap();
}
