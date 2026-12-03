//! 从出货 `msime-pinyin.db` 和 `msime-english.db` 编译生成零拷贝 mmap 滑行词库 `msime-glide.bin`。
//!
//! 用法：
//! `cargo run --release -p msime-engine --example build_glide_bin -- <pinyin.db> <english.db> <output/msime-glide.bin>`

use std::path::PathBuf;

use msime_engine::build_glide_lexicon_bin;

fn main() {
    let args: Vec<String> = std::env::args().collect();
    if args.len() < 4 {
        eprintln!(
            "Usage: {} <msime-pinyin.db> <msime-english.db> <output/msime-glide.bin>",
            args[0]
        );
        std::process::exit(2);
    }
    let pinyin_db = PathBuf::from(&args[1]);
    let english_db = PathBuf::from(&args[2]);
    let output = PathBuf::from(&args[3]);
    let en_opt = (!english_db.as_os_str().is_empty() && english_db.exists()).then_some(english_db.as_path());
    match build_glide_lexicon_bin(&pinyin_db, en_opt, &output) {
        Ok(stats) => {
            println!(
                "Built {}: quanpin={} english={} bigram_pairs={} word_trie_nodes={} size={:.2} MB",
                output.display(),
                stats.quanpin_entries,
                stats.english_entries,
                stats.bigram_nonzero_pairs,
                stats.word_trie_nodes,
                stats.total_bytes as f64 / (1024.0 * 1024.0)
            );
        }
        Err(err) => {
            eprintln!("Failed to build msime-glide.bin: {err}");
            std::process::exit(1);
        }
    }
}
