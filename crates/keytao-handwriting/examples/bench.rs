//! Accuracy, latency, and peak-memory benchmark for `keytao-handwriting`.
//!
//! Uses a custom `GlobalAlloc` wrapper (same methodology as `kbmem`) so peak
//! heap allocation and `unload()` reclamation are measured directly.
//!
//! Run:
//!   cargo run --release -p keytao-handwriting --example bench -- \
//!       --model crates/keytao-handwriting/models/ppocrv6-small.onnx \
//!       --graphics /path/to/graphics.txt \
//!       --count 300

use std::alloc::{GlobalAlloc, Layout, System};
use std::collections::HashMap;
use std::fs::File;
use std::io::{BufRead, BufReader};
use std::sync::atomic::{AtomicUsize, Ordering::Relaxed};
use std::time::Instant;

use keytao_handwriting::{RecognizeOptions, Recognizer};

struct TrackingAlloc;
static CUR: AtomicUsize = AtomicUsize::new(0);
static PEAK: AtomicUsize = AtomicUsize::new(0);

#[inline]
fn record_alloc(n: usize) {
    let cur = CUR.fetch_add(n, Relaxed) + n;
    PEAK.fetch_max(cur, Relaxed);
}

unsafe impl GlobalAlloc for TrackingAlloc {
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
        record_alloc(layout.size());
        System.alloc(layout)
    }

    unsafe fn dealloc(&self, ptr: *mut u8, layout: Layout) {
        CUR.fetch_sub(layout.size(), Relaxed);
        System.dealloc(ptr, layout)
    }

    unsafe fn realloc(&self, ptr: *mut u8, layout: Layout, new_size: usize) -> *mut u8 {
        record_alloc(new_size);
        CUR.fetch_sub(layout.size(), Relaxed);
        System.realloc(ptr, layout, new_size)
    }
}

#[global_allocator]
static GLOBAL: TrackingAlloc = TrackingAlloc;

fn mb(bytes: usize) -> f64 {
    bytes as f64 / (1024.0 * 1024.0)
}

struct Rng(u64);
impl Rng {
    fn new(seed: u64) -> Self {
        Self(seed.max(1))
    }
    fn next_u64(&mut self) -> u64 {
        let mut x = self.0;
        x ^= x << 13;
        x ^= x >> 7;
        x ^= x << 17;
        self.0 = x;
        x
    }
    fn uniform(&mut self, lo: f32, hi: f32) -> f32 {
        let u = (self.next_u64() >> 11) as f64 / ((1u64 << 53) as f64);
        lo + (hi - lo) * u as f32
    }
    fn gauss(&mut self, mean: f32, std: f32) -> f32 {
        let u1 = self.uniform(1e-7, 1.0);
        let u2 = self.uniform(0.0, 1.0);
        let z = (-2.0 * u1.ln()).sqrt() * (std::f32::consts::TAU * u2).cos();
        mean + std * z
    }
}

fn load_graphics(path: &str) -> HashMap<char, Vec<Vec<(f32, f32)>>> {
    let mut map = HashMap::new();
    let f = File::open(path).expect("open graphics.txt");
    for line in BufReader::new(f).lines() {
        let line = line.unwrap();
        let v: serde_json::Value = serde_json::from_str(&line).unwrap();
        let ch = v["character"].as_str().unwrap().chars().next().unwrap();
        let medians = v["medians"].as_array().unwrap();
        let mut strokes = Vec::with_capacity(medians.len());
        for s in medians {
            let pts = s
                .as_array()
                .unwrap()
                .iter()
                .map(|p| {
                    let a = p.as_array().unwrap();
                    let x = a[0].as_f64().unwrap() as f32 / 1024.0;
                    let y = (900.0 - a[1].as_f64().unwrap() as f32) / 1024.0;
                    (x, y)
                })
                .collect();
            strokes.push(pts);
        }
        map.insert(ch, strokes);
    }
    map
}

fn smooth(pts: &[(f32, f32)], n: usize) -> Vec<(f32, f32)> {
    if pts.len() < 2 {
        return pts.to_vec();
    }
    let mut dists = Vec::with_capacity(pts.len());
    dists.push(0.0f32);
    for w in pts.windows(2) {
        let d = ((w[1].0 - w[0].0).powi(2) + (w[1].1 - w[0].1).powi(2)).sqrt();
        dists.push(dists.last().unwrap() + d);
    }
    let total = *dists.last().unwrap();
    if total <= 1e-6 {
        return pts.to_vec();
    }
    let mut out = Vec::with_capacity(n);
    let mut j = 0usize;
    for i in 0..n {
        let t = total * (i as f32) / ((n - 1) as f32);
        while j + 2 < dists.len() && dists[j + 1] < t {
            j += 1;
        }
        let k = (t - dists[j]) / (dists[j + 1] - dists[j]).max(1e-9);
        out.push((
            pts[j].0 + k * (pts[j + 1].0 - pts[j].0),
            pts[j].1 + k * (pts[j + 1].1 - pts[j].1),
        ));
    }
    out
}

fn synthesize_char(
    strokes: &[Vec<(f32, f32)>],
    level: usize,
    rng: &mut Rng,
) -> Vec<Vec<(f32, f32)>> {
    let j_std = [0.012f32, 0.035, 0.055][level];
    let sl = rng.gauss(0.0, [0.04, 0.12, 0.20][level]);
    let rot = rng.gauss(0.0, [0.02, 0.06, 0.10][level]);
    let sx = rng.uniform(0.8, 1.1);
    let mut out: Vec<Vec<(f32, f32)>> = Vec::new();
    for s in strokes {
        let p = smooth(s, 14);
        let dx = rng.gauss(0.0, j_std);
        let dy = rng.gauss(0.0, j_std);
        let k = rng.gauss(1.0, [0.03, 0.10, 0.16][level]);
        let a = rng.gauss(0.0, [0.03, 0.09, 0.15][level]);
        let cx = p.iter().map(|q| q.0).sum::<f32>() / p.len() as f32;
        let cy = p.iter().map(|q| q.1).sum::<f32>() / p.len() as f32;
        let ph = rng.uniform(0.0, std::f32::consts::TAU);
        let am = rng.gauss(0.0, j_std * 0.7);
        let mut q2 = Vec::with_capacity(p.len());
        for (i, &(mut x, mut y)) in p.iter().enumerate() {
            x -= cx;
            y -= cy;
            let (nx, ny) = (
                x * k * a.cos() - y * k * a.sin(),
                x * k * a.sin() + y * k * a.cos(),
            );
            let w = am * (ph + 3.1 * i as f32 / p.len() as f32).sin();
            let x2 = nx + cx + dx + w;
            let y2 = ny + cy + dy + w * 0.6;
            let u = (x2 - 0.5 - sl * (y2 - 0.5)) * sx;
            let v = y2 - 0.5;
            q2.push((
                0.5 + u * rot.cos() - v * rot.sin(),
                0.5 + u * rot.sin() + v * rot.cos(),
            ));
        }
        if level == 2 && !out.is_empty() && rng.uniform(0.0, 1.0) < 0.3 {
            out.last_mut().unwrap().extend(q2);
        } else {
            out.push(q2);
        }
    }
    out
}

fn compose_line(chars: &[Vec<Vec<(f32, f32)>>]) -> (Vec<Vec<(f32, f32)>>, f32, f32) {
    let mut xs = 0.0f32;
    let mut out = Vec::new();
    for ch in chars {
        let min_x = ch
            .iter()
            .flat_map(|s| s.iter())
            .map(|p| p.0)
            .fold(f32::INFINITY, f32::min);
        let max_x = ch
            .iter()
            .flat_map(|s| s.iter())
            .map(|p| p.0)
            .fold(f32::NEG_INFINITY, f32::max);
        let shift = xs - min_x;
        for s in ch {
            out.push(s.iter().map(|&(x, y)| (x + shift, y)).collect());
        }
        xs += (max_x - min_x) + 0.10;
    }
    (out, (xs - 0.10).max(1.0), 1.0)
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    let mut model_path = String::new();
    let mut graphics_path = String::new();
    let mut pool_path = String::new();
    let mut count: usize = 300;
    let mut i = 1;
    while i < args.len() {
        match args[i].as_str() {
            "--model" => {
                model_path = args[i + 1].clone();
                i += 2;
            }
            "--graphics" => {
                graphics_path = args[i + 1].clone();
                i += 2;
            }
            "--pool" => {
                pool_path = args[i + 1].clone();
                i += 2;
            }
            "--count" => {
                count = args[i + 1].parse().unwrap();
                i += 2;
            }
            _ => i += 1,
        }
    }
    assert!(!model_path.is_empty(), "--model required");

    // Measure memory cleanly BEFORE loading graphics.txt so graphics.txt does
    // not pollute the recognizer heap probe.
    let base_before_load = CUR.load(Relaxed);
    PEAK.store(base_before_load, Relaxed);
    let t_load = Instant::now();
    let rec = Recognizer::load_file(&model_path).expect("load model");
    let load_ms = t_load.elapsed().as_secs_f64() * 1e3;
    let peak_after_load = PEAK.load(Relaxed).saturating_sub(base_before_load);
    let resident_after_load = CUR.load(Relaxed).saturating_sub(base_before_load);

    // Warmup + single-char & 4-char peak memory probe using synthetic strokes
    let one_char_strokes: Vec<Vec<(f32, f32)>> = vec![
        vec![(0.2, 0.3), (0.8, 0.3)],
        vec![(0.5, 0.15), (0.5, 0.85)],
    ];
    let one_slices: Vec<&[(f32, f32)]> = one_char_strokes.iter().map(|s| s.as_slice()).collect();
    let one_opts = RecognizeOptions {
        area_width: 1.0,
        area_height: 1.0,
        ..Default::default()
    };
    let _ = rec.recognize(&one_slices, &one_opts).unwrap();
    let peak_after_one = PEAK.load(Relaxed).saturating_sub(base_before_load);

    // 4-char stroke probe
    let four_chars: Vec<Vec<Vec<(f32, f32)>>> = (0..4).map(|_| one_char_strokes.clone()).collect();
    let (four_strokes, four_w, four_h) = compose_line(&four_chars);
    let four_slices: Vec<&[(f32, f32)]> = four_strokes.iter().map(|s| s.as_slice()).collect();
    let four_opts = RecognizeOptions {
        area_width: four_w,
        area_height: four_h,
        ..Default::default()
    };
    let mut one_times = Vec::new();
    for _ in 0..10 {
        let t = Instant::now();
        let _ = rec.recognize(&one_slices, &one_opts).unwrap();
        one_times.push(t.elapsed().as_secs_f64() * 1e3);
    }
    let mut four_times = Vec::new();
    for _ in 0..10 {
        let t = Instant::now();
        let _ = rec.recognize(&four_slices, &four_opts).unwrap();
        four_times.push(t.elapsed().as_secs_f64() * 1e3);
    }
    let peak_total = PEAK.load(Relaxed).saturating_sub(base_before_load);
    let resident_after_run = CUR.load(Relaxed).saturating_sub(base_before_load);

    one_times.sort_by(|a, b| a.total_cmp(b));
    four_times.sort_by(|a, b| a.total_cmp(b));
    println!("=== MODEL: {model_path} ===");
    println!(
        "load: {load_ms:.1} ms | peak_load: {:.2} MB | peak_run: {:.2} MB | resident: {:.2} MB (after_one_peak: {:.2} MB)",
        mb(peak_after_load),
        mb(peak_total),
        mb(resident_after_run),
        mb(peak_after_one)
    );
    println!(
        "latency (1 thread, median): 1-char = {:.1} ms, 4-char = {:.1} ms",
        one_times[one_times.len() / 2],
        four_times[four_times.len() / 2]
    );
    let _ = resident_after_load;

    if graphics_path.is_empty() {
        rec.unload();
        let after_unload = CUR.load(Relaxed).saturating_sub(base_before_load);
        println!("after unload kept: {:.2} MB", mb(after_unload));
        return;
    }

    // Quality evaluation on graphics.txt
    let med = load_graphics(&graphics_path);
    let allowed: Option<std::collections::HashSet<char>> = if pool_path.is_empty() {
        None
    } else {
        Some(
            std::fs::read_to_string(&pool_path)
                .expect("read pool")
                .chars()
                .collect(),
        )
    };
    let mut pool: Vec<char> = med
        .keys()
        .copied()
        .filter(|c| allowed.as_ref().map_or(true, |s| s.contains(c)))
        .collect();
    pool.sort();
    // Deterministic shuffle
    let mut rng = Rng::new(7);
    for idx in (1..pool.len()).rev() {
        let j = (rng.next_u64() as usize) % (idx + 1);
        pool.swap(idx, j);
    }
    let test_chars: Vec<char> = pool.into_iter().take(count).collect();

    for lv in 0..=2 {
        let mut top1 = 0usize;
        let mut top5 = 0usize;
        let mut top10 = 0usize;
        let t0 = Instant::now();
        for &ch in &test_chars {
            let st = synthesize_char(&med[&ch], lv, &mut rng);
            let slices: Vec<&[(f32, f32)]> = st.iter().map(|s| s.as_slice()).collect();
            let cands = rec.recognize(&slices, &one_opts).unwrap();
            let target = ch.to_string();
            if cands.first().is_some_and(|c| c.text == target) {
                top1 += 1;
            }
            if cands.iter().take(5).any(|c| c.text == target) {
                top5 += 1;
            }
            if cands.iter().take(10).any(|c| c.text == target) {
                top10 += 1;
            }
        }
        let avg_ms = t0.elapsed().as_secs_f64() * 1e3 / test_chars.len() as f64;
        println!(
            "single lv={lv} (N={}): top1={:.1}% top5={:.1}% top10={:.1}% | avg={avg_ms:.1} ms",
            test_chars.len(),
            100.0 * top1 as f64 / test_chars.len() as f64,
            100.0 * top5 as f64 / test_chars.len() as f64,
            100.0 * top10 as f64 / test_chars.len() as f64,
        );
    }

    let words = [
        "今天天气很好",
        "我们明天见",
        "晚上一起吃饭",
        "输入法支持手写",
        "请把文件发给我",
        "谢谢你的帮助",
        "高铁几点出发",
        "会议改到下午",
        "孩子放学回家",
        "这个问题解决了",
    ];
    for lv in 0..=2 {
        let mut ok = 0usize;
        let mut tot = 0usize;
        let mut samples = Vec::new();
        let mut four_char_ms = Vec::new();
        for rep in 0..4 {
            for &w in &words {
                let chars: Vec<Vec<Vec<(f32, f32)>>> = w
                    .chars()
                    .map(|c| synthesize_char(&med[&c], lv, &mut rng))
                    .collect();
                let (line_strokes, lw, lh) = compose_line(&chars);
                let slices: Vec<&[(f32, f32)]> = line_strokes.iter().map(|s| s.as_slice()).collect();
                let opts = RecognizeOptions {
                    area_width: lw,
                    area_height: lh,
                    ..Default::default()
                };
                let t = Instant::now();
                let cands = rec.recognize(&slices, &opts).unwrap();
                let dt = t.elapsed().as_secs_f64() * 1e3;
                if w.chars().count() == 5 || w.chars().count() == 6 {
                    four_char_ms.push(dt);
                }
                let pred = cands.first().map(|c| c.text.as_str()).unwrap_or("");
                let w_chars: Vec<char> = w.chars().collect();
                let p_chars: Vec<char> = pred.chars().collect();
                tot += w_chars.len();
                if p_chars.len() == w_chars.len() {
                    ok += w_chars
                        .iter()
                        .zip(p_chars.iter())
                        .filter(|(a, b)| a == b)
                        .count();
                } else {
                    ok += w_chars.iter().filter(|c| p_chars.contains(c)).count();
                }
                if rep == 0 && samples.len() < 5 {
                    samples.push(format!(
                        "{pred} (alt:{})",
                        cands.get(1).map(|c| c.text.as_str()).unwrap_or("-")
                    ));
                }
            }
        }
        println!(
            "line   lv={lv}: char_acc={:.1}% | samples={samples:?}",
            100.0 * ok as f64 / tot as f64
        );
    }

    // Verify unload frees recognizer memory cleanly.
    drop(med);
    let before_unload = CUR.load(Relaxed);
    rec.unload();
    let after_unload = CUR.load(Relaxed);
    println!(
        "unload reclaimed: {:.2} MB (before={:.2} MB -> after={:.2} MB)",
        mb(before_unload.saturating_sub(after_unload)),
        mb(before_unload),
        mb(after_unload),
    );
}
