//! Shared by the Windows and Linux raster panels, which both use tiny-skia.

use keytao_theme::{PanelMaterial, PanelShadow, ResolvedImeTheme, RgbaColor};
use std::{
    fs,
    io::Read,
    path::{Path as FilePath, PathBuf},
    time::{Duration, Instant, SystemTime},
};
use tiny_skia::*;

#[derive(Default)]
pub(super) struct PanelBackground {
    id: String,
    stamp: Option<(PathBuf, u64, SystemTime)>,
    checked: Option<Instant>,
    image: Option<Pixmap>,
    revision: u64,
}

/// What a surface has beyond its solid color. Without stops the color stays.
#[derive(Clone, Copy, Default)]
pub(super) struct Finish<'a> {
    stops: &'a [RgbaColor],
    angle: f32,
    /// A light line inside the top border, with its width.
    highlight: Option<(RgbaColor, f32)>,
}

impl<'a> Finish<'a> {
    pub(super) fn panel(theme: &'a ResolvedImeTheme, scale: f32) -> Self {
        let panel = &theme.panel;
        Self {
            stops: &panel.background_gradient,
            angle: panel.background_gradient_angle.unwrap_or(180.0),
            highlight: panel.highlight_color.map(|color| (color, scale)),
        }
    }

    pub(super) fn mode_hint(theme: &'a ResolvedImeTheme, scale: f32) -> Self {
        if theme.mode_hint_follows_panel() {
            Self::panel(theme, scale)
        } else {
            Self::default()
        }
    }

    pub(super) fn selection(theme: &'a ResolvedImeTheme) -> Self {
        let candidate = &theme.candidate;
        Self {
            stops: &candidate.selected_background_gradient,
            angle: candidate.selected_background_gradient_angle.unwrap_or(180.0),
            highlight: None,
        }
    }

    /// The CSS geometry of a linear gradient: 180 runs down, 90 to the right.
    fn shader(&self, x: f32, y: f32, width: f32, height: f32) -> Option<Shader<'static>> {
        if self.stops.len() < 2 {
            return None;
        }
        let (sin, cos) = self.angle.to_radians().sin_cos();
        let half = ((width * sin).abs() + (height * cos).abs()) * 0.5;
        let (center_x, center_y) = (x + width * 0.5, y + height * 0.5);
        let last = (self.stops.len() - 1) as f32;
        LinearGradient::new(
            Point::from_xy(center_x - sin * half, center_y + cos * half),
            Point::from_xy(center_x + sin * half, center_y - cos * half),
            self.stops
                .iter()
                .enumerate()
                .map(|(index, color)| GradientStop::new(index as f32 / last, tiny_color(*color)))
                .collect(),
            SpreadMode::Pad,
            Transform::identity(),
        )
    }
}

/// Panel background image for the mode hint, only when it follows the panel surface.
#[allow(dead_code)]
pub(super) fn mode_hint_background_image(theme: &ResolvedImeTheme) -> Option<&str> {
    theme
        .mode_hint_follows_panel()
        .then_some(theme.panel.background_image.as_deref())
        .flatten()
}

/// Panel material for the mode hint, only when it follows the panel surface.
#[allow(dead_code)]
pub(super) fn mode_hint_material(theme: &ResolvedImeTheme) -> PanelMaterial {
    if theme.mode_hint_follows_panel() {
        theme.panel.material
    } else {
        PanelMaterial::Flat
    }
}

impl PanelBackground {
    #[allow(dead_code)]
    pub(super) fn clear(&mut self) {
        let next_rev = self.revision.wrapping_add(1);
        *self = Self::default();
        self.revision = next_rev;
    }

    #[allow(dead_code)]
    pub(super) fn image_revision(&mut self, id: Option<&str>) -> u64 {
        let _ = self.image(id, keytao_theme::default_user_theme_path);
        self.revision
    }

    #[allow(clippy::too_many_arguments)]
    pub(super) fn draw(
        &mut self,
        pm: &mut Pixmap,
        id: Option<&str>,
        radius: f32,
        fill: RgbaColor,
        border: RgbaColor,
        border_width: f32,
        image_scale: Option<f32>,
        material: PanelMaterial,
        finish: Finish,
    ) {
        let width = pm.width() as f32;
        let height = pm.height() as f32;
        let image = self.image(id, keytao_theme::default_user_theme_path);
        draw_surface(
            pm,
            0.0,
            0.0,
            width,
            height,
            radius,
            fill,
            border,
            border_width,
            image.map(|image| (image, image_scale)),
            material,
            finish,
        );
    }

    fn image(
        &mut self,
        id: Option<&str>,
        theme_path: impl FnOnce() -> Option<PathBuf>,
    ) -> Option<&Pixmap> {
        let Some(id) = id.filter(|id| keytao_theme::is_theme_background_id(id)) else {
            if !self.id.is_empty() {
                *self = Self::default();
            }
            return None;
        };
        let changed = self.id != id;
        if changed
            || self
                .checked
                .is_none_or(|checked| checked.elapsed() >= Duration::from_secs(2))
        {
            let dir = theme_path()?.with_file_name("theme-backgrounds");
            let found = ["jpg", "png"].into_iter().find_map(|ext| {
                let path = dir.join(format!("{id}.{ext}"));
                let meta = fs::symlink_metadata(&path).ok()?;
                if !meta.is_file() {
                    return None;
                }
                Some((path, meta.len(), meta.modified().ok()?))
            });
            if changed || found != self.stamp {
                self.image = found
                    .as_ref()
                    .and_then(|(path, len, _)| load_background_image(path, *len));
                self.stamp = found;
                self.id = id.to_owned();
                self.revision = self.revision.wrapping_add(1);
            }
            self.checked = Some(Instant::now());
        }
        self.image.as_ref()
    }
}

fn load_background_image(path: &FilePath, len: u64) -> Option<Pixmap> {
    const MAX_BYTES: u64 = 16 * 1024 * 1024;
    if !(24..=MAX_BYTES).contains(&len) {
        return None;
    }
    let mut bytes = Vec::with_capacity(len as usize);
    fs::File::open(path)
        .ok()?
        .take(MAX_BYTES + 1)
        .read_to_end(&mut bytes)
        .ok()?;
    if bytes.len() as u64 != len {
        return None;
    }
    if bytes.get(..16) == Some(b"\x89PNG\r\n\x1a\n\0\0\0\rIHDR".as_slice()) {
        let width = u32::from_be_bytes(bytes[16..20].try_into().ok()?);
        let height = u32::from_be_bytes(bytes[20..24].try_into().ok()?);
        if !(1..=1600).contains(&width) || !(1..=1600).contains(&height) {
            return None;
        }
        return Pixmap::decode_png(&bytes).ok();
    }
    if bytes.get(..2) == Some(&[0xFF, 0xD8]) {
        return decode_baseline_jpeg(&bytes);
    }
    None
}

/// Minimal safe baseline sequential JPEG (SOF0, 8-bit) decoder so Windows and
/// Linux panels decode bundled `.jpg` backgrounds without adding a new crate.
fn decode_baseline_jpeg(data: &[u8]) -> Option<Pixmap> {
    const ZIGZAG: [usize; 64] = [
        0, 1, 8, 16, 9, 2, 3, 10, 17, 24, 32, 25, 18, 11, 4, 5, 12, 19, 26, 33, 40, 48, 41, 34,
        27, 20, 13, 6, 7, 14, 21, 28, 35, 42, 49, 56, 57, 50, 43, 36, 29, 22, 15, 23, 30, 37, 44,
        51, 58, 59, 52, 45, 38, 31, 39, 46, 53, 60, 61, 54, 47, 55, 62, 63,
    ];

    #[derive(Clone, Default)]
    struct HuffTable {
        defined: bool,
        max_code: [i32; 17],
        val_offset: [i32; 17],
        values: Vec<u8>,
    }

    #[derive(Clone, Copy, Default)]
    struct Comp {
        id: u8,
        h: usize,
        v: usize,
        q: usize,
        dc_t: usize,
        ac_t: usize,
    }

    if data.len() < 4 || data[0] != 0xFF || data[1] != 0xD8 {
        return None;
    }
    let mut pos = 2usize;
    let mut qtables = [[0u16; 64]; 4];
    let mut qdefined = [false; 4];
    let mut dc_tables: [HuffTable; 4] = std::array::from_fn(|_| HuffTable::default());
    let mut ac_tables: [HuffTable; 4] = std::array::from_fn(|_| HuffTable::default());
    let mut width = 0usize;
    let mut height = 0usize;
    let mut ncomp = 0usize;
    let mut comps = [Comp::default(); 3];
    let mut restart_interval = 0usize;
    let mut scan_start = None;

    while pos < data.len() {
        while pos < data.len() && data[pos] != 0xFF {
            pos += 1;
        }
        while pos < data.len() && data[pos] == 0xFF {
            pos += 1;
        }
        if pos >= data.len() {
            break;
        }
        let marker = data[pos];
        pos += 1;
        if marker == 0xD9 {
            break;
        }
        if marker == 0x00 || marker == 0x01 || (0xD0..=0xD8).contains(&marker) {
            continue;
        }
        let seg_len = usize::from(u16::from_be_bytes([*data.get(pos)?, *data.get(pos + 1)?]));
        if seg_len < 2 || pos + seg_len > data.len() {
            return None;
        }
        let payload = &data[pos + 2..pos + seg_len];
        pos += seg_len;
        match marker {
            0xDB => {
                let mut i = 0;
                while i < payload.len() {
                    let info = payload[i];
                    i += 1;
                    let pq = info >> 4;
                    let tq = usize::from(info & 0x0F);
                    if tq >= 4 || pq > 1 {
                        return None;
                    }
                    if pq == 0 {
                        let slice = payload.get(i..i + 64)?;
                        for (dst, &src) in qtables[tq].iter_mut().zip(slice) {
                            *dst = u16::from(src);
                        }
                        i += 64;
                    } else {
                        let slice = payload.get(i..i + 128)?;
                        for (k, dst) in qtables[tq].iter_mut().enumerate() {
                            *dst = u16::from_be_bytes([slice[2 * k], slice[2 * k + 1]]);
                        }
                        i += 128;
                    }
                    qdefined[tq] = true;
                }
            }
            0xC4 => {
                let mut i = 0;
                while i < payload.len() {
                    let info = payload[i];
                    i += 1;
                    let tc = info >> 4;
                    let th = usize::from(info & 0x0F);
                    if tc > 1 || th >= 4 {
                        return None;
                    }
                    let counts = payload.get(i..i + 16)?;
                    i += 16;
                    let total: usize = counts.iter().map(|&c| usize::from(c)).sum();
                    if total > 256 {
                        return None;
                    }
                    let vals = payload.get(i..i + total)?;
                    i += total;
                    let mut table = HuffTable {
                        defined: true,
                        max_code: [-1; 17],
                        val_offset: [0; 17],
                        values: vals.to_vec(),
                    };
                    let mut code = 0i32;
                    let mut offset = 0i32;
                    for bits in 1..=16 {
                        let count = i32::from(counts[bits - 1]);
                        if count > 0 {
                            table.val_offset[bits] = offset - code;
                            code += count;
                            table.max_code[bits] = code - 1;
                            offset += count;
                        }
                        code <<= 1;
                    }
                    if tc == 0 {
                        dc_tables[th] = table;
                    } else {
                        ac_tables[th] = table;
                    }
                }
            }
            0xDD => {
                if payload.len() != 2 {
                    return None;
                }
                restart_interval = usize::from(u16::from_be_bytes([payload[0], payload[1]]));
            }
            0xC0 => {
                if payload.len() < 6 || payload[0] != 8 {
                    return None;
                }
                height = usize::from(u16::from_be_bytes([payload[1], payload[2]]));
                width = usize::from(u16::from_be_bytes([payload[3], payload[4]]));
                ncomp = usize::from(payload[5]);
                if !(1..=1600).contains(&width)
                    || !(1..=1600).contains(&height)
                    || (ncomp != 1 && ncomp != 3)
                    || payload.len() != 6 + 3 * ncomp
                {
                    return None;
                }
                for c in 0..ncomp {
                    let id = payload[6 + 3 * c];
                    let hv = payload[7 + 3 * c];
                    let q = usize::from(payload[8 + 3 * c]);
                    let h = usize::from(hv >> 4);
                    let v = usize::from(hv & 0x0F);
                    if !(1..=4).contains(&h) || !(1..=4).contains(&v) || q >= 4 {
                        return None;
                    }
                    comps[c] = Comp {
                        id,
                        h,
                        v,
                        q,
                        dc_t: 0,
                        ac_t: 0,
                    };
                }
            }
            0xC1..=0xC3 | 0xC5..=0xC7 | 0xC9..=0xCB | 0xCD..=0xCF => return None,
            0xDA => {
                if ncomp == 0 || payload.len() != 1 + 2 * ncomp + 3 {
                    return None;
                }
                if usize::from(payload[0]) != ncomp {
                    return None;
                }
                let mut seen = [false; 3];
                for s in 0..ncomp {
                    let sel = payload[1 + 2 * s];
                    let td_ta = payload[2 + 2 * s];
                    let td = usize::from(td_ta >> 4);
                    let ta = usize::from(td_ta & 0x0F);
                    if td >= 4 || ta >= 4 {
                        return None;
                    }
                    let idx = (0..ncomp).find(|&c| comps[c].id == sel)?;
                    if seen[idx] {
                        return None;
                    }
                    seen[idx] = true;
                    comps[idx].dc_t = td;
                    comps[idx].ac_t = ta;
                }
                if payload[1 + 2 * ncomp] != 0
                    || payload[2 + 2 * ncomp] != 63
                    || payload[3 + 2 * ncomp] != 0
                {
                    return None;
                }
                scan_start = Some(pos);
                break;
            }
            _ => {}
        }
    }

    let scan_pos = scan_start?;
    for c in 0..ncomp {
        if !qdefined[comps[c].q]
            || !dc_tables[comps[c].dc_t].defined
            || !ac_tables[comps[c].ac_t].defined
        {
            return None;
        }
    }
    let max_h = comps[..ncomp].iter().map(|c| c.h).max()?;
    let max_v = comps[..ncomp].iter().map(|c| c.v).max()?;
    let mcu_w = max_h * 8;
    let mcu_h = max_v * 8;
    let mcus_x = width.div_ceil(mcu_w);
    let mcus_y = height.div_ceil(mcu_h);

    struct BitReader<'a> {
        data: &'a [u8],
        pos: usize,
        buf: u32,
        bits: u8,
    }

    impl<'a> BitReader<'a> {
        fn refill(&mut self) {
            while self.bits <= 24 && self.pos < self.data.len() {
                let b = self.data[self.pos];
                if b == 0xFF {
                    if self.pos + 1 >= self.data.len() {
                        break;
                    }
                    let next = self.data[self.pos + 1];
                    if next == 0x00 {
                        self.pos += 2;
                    } else {
                        break;
                    }
                } else {
                    self.pos += 1;
                }
                self.buf = (self.buf << 8) | u32::from(b);
                self.bits += 8;
            }
        }

        fn read_bits(&mut self, n: u8) -> Option<i32> {
            if n == 0 {
                return Some(0);
            }
            if self.bits < n {
                self.refill();
            }
            if self.bits < n {
                return None;
            }
            self.bits -= n;
            Some(((self.buf >> self.bits) & ((1u32 << n) - 1)) as i32)
        }

        fn decode_huff(&mut self, table: &HuffTable) -> Option<u8> {
            let mut code = 0i32;
            for len in 1..=16usize {
                code = (code << 1) | self.read_bits(1)?;
                if code <= table.max_code[len] {
                    let idx = usize::try_from(code + table.val_offset[len]).ok()?;
                    return table.values.get(idx).copied();
                }
            }
            None
        }

        fn receive_extend(&mut self, n: u8) -> Option<i32> {
            if n == 0 {
                return Some(0);
            }
            let v = self.read_bits(n)?;
            let half = 1i32 << (n - 1);
            Some(if v < half { v - ((1i32 << n) - 1) } else { v })
        }

        fn consume_restart(&mut self) -> Option<()> {
            // Rewind any unread whole bytes sitting in the bit buffer.
            let whole = usize::from(self.bits / 8);
            for _ in 0..whole {
                self.pos = self.pos.checked_sub(1)?;
                if self.pos > 0 && self.data[self.pos] == 0x00 && self.data[self.pos - 1] == 0xFF {
                    self.pos -= 1;
                }
            }
            self.bits = 0;
            self.buf = 0;
            while self.pos < self.data.len() && self.data[self.pos] != 0xFF {
                self.pos += 1;
            }
            while self.pos < self.data.len() && self.data[self.pos] == 0xFF {
                self.pos += 1;
            }
            let marker = *self.data.get(self.pos)?;
            if !(0xD0..=0xD7).contains(&marker) {
                return None;
            }
            self.pos += 1;
            Some(())
        }
    }

    // Separable 1D IDCT basis: cos((2*x + 1) * u * pi / 16) * alpha(u) / 2.
    let mut cos_tab = [[0.0f32; 8]; 8];
    for x in 0..8 {
        for u in 0..8 {
            let alpha = if u == 0 {
                std::f32::consts::FRAC_1_SQRT_2
            } else {
                1.0
            };
            cos_tab[x][u] =
                (((2 * x + 1) * u) as f32 * std::f32::consts::PI / 16.0).cos() * alpha * 0.5;
        }
    }
    let idct = |coeffs: &[f32; 64], out: &mut [f32; 64]| {
        let mut tmp = [0.0f32; 64];
        for r in 0..8 {
            let row = r * 8;
            for x in 0..8 {
                let mut sum = 0.0f32;
                for u in 0..8 {
                    sum += coeffs[row + u] * cos_tab[x][u];
                }
                tmp[row + x] = sum;
            }
        }
        for y in 0..8 {
            for x in 0..8 {
                let mut sum = 0.0f32;
                for r in 0..8 {
                    sum += tmp[r * 8 + x] * cos_tab[y][r];
                }
                out[y * 8 + x] = (sum + 128.0).clamp(0.0, 255.0);
            }
        }
    };

    let mut pixmap = Pixmap::new(width as u32, height as u32)?;
    let pixels = pixmap.data_mut();
    let mut reader = BitReader {
        data,
        pos: scan_pos,
        buf: 0,
        bits: 0,
    };
    let mut dc_pred = [0i32; 3];
    let mut mcu_index = 0usize;
    let mut comp_blocks = [[[0.0f32; 64]; 16]; 3];

    for mcu_y in 0..mcus_y {
        for mcu_x in 0..mcus_x {
            if restart_interval > 0 && mcu_index > 0 && mcu_index % restart_interval == 0 {
                reader.consume_restart()?;
                dc_pred = [0; 3];
            }
            mcu_index += 1;

            for c in 0..ncomp {
                let comp = comps[c];
                let qtable = &qtables[comp.q];
                let dc_t = &dc_tables[comp.dc_t];
                let ac_t = &ac_tables[comp.ac_t];
                for blk in 0..(comp.h * comp.v) {
                    let mut coeffs = [0.0f32; 64];
                    let s = reader.decode_huff(dc_t)?;
                    if s > 11 {
                        return None;
                    }
                    let diff = reader.receive_extend(s)?;
                    dc_pred[c] = dc_pred[c].wrapping_add(diff);
                    // Float: a damaged file can add the DC value up beyond i32.
                    coeffs[0] = dc_pred[c] as f32 * f32::from(qtable[0]);

                    let mut k = 1usize;
                    while k < 64 {
                        let rs = reader.decode_huff(ac_t)?;
                        let run = usize::from(rs >> 4);
                        let size = rs & 0x0F;
                        if size == 0 {
                            if run == 15 {
                                k += 16;
                                continue;
                            }
                            break;
                        }
                        if size > 10 {
                            return None;
                        }
                        k += run;
                        if k >= 64 {
                            return None;
                        }
                        let val = reader.receive_extend(size)?;
                        coeffs[ZIGZAG[k]] = (val * i32::from(qtable[k])) as f32;
                        k += 1;
                    }
                    idct(&coeffs, &mut comp_blocks[c][blk]);
                }
            }

            let y_base = mcu_y * mcu_h;
            let x_base = mcu_x * mcu_w;
            let y_limit = mcu_h.min(height - y_base);
            let x_limit = mcu_w.min(width - x_base);
            for py in 0..y_limit {
                let row_offset = (y_base + py) * width + x_base;
                for px in 0..x_limit {
                    let sample = |c: usize| {
                        let comp = comps[c];
                        let cy = py * comp.v / max_v;
                        let cx = px * comp.h / max_h;
                        comp_blocks[c][(cy / 8) * comp.h + (cx / 8)][(cy % 8) * 8 + (cx % 8)]
                    };
                    let (r, g, b) = if ncomp == 1 {
                        let y = sample(0).round() as u8;
                        (y, y, y)
                    } else {
                        let y = sample(0);
                        let cb = sample(1) - 128.0;
                        let cr = sample(2) - 128.0;
                        let r = (y + 1.402 * cr).round().clamp(0.0, 255.0) as u8;
                        let g = (y - 0.344136 * cb - 0.714136 * cr)
                            .round()
                            .clamp(0.0, 255.0) as u8;
                        let b = (y + 1.772 * cb).round().clamp(0.0, 255.0) as u8;
                        (r, g, b)
                    };
                    let dst = (row_offset + px) * 4;
                    pixels[dst] = r;
                    pixels[dst + 1] = g;
                    pixels[dst + 2] = b;
                    pixels[dst + 3] = 255;
                }
            }
        }
    }
    Some(pixmap)
}

#[allow(clippy::too_many_arguments)]
pub(super) fn draw_rounded_rect(
    pm: &mut Pixmap,
    x: f32,
    y: f32,
    width: f32,
    height: f32,
    radius: f32,
    fill: RgbaColor,
    border: RgbaColor,
    border_width: f32,
) {
    let finish = Finish::default();
    draw_finished_rect(pm, x, y, width, height, radius, fill, border, border_width, finish);
}

#[allow(clippy::too_many_arguments)]
pub(super) fn draw_finished_rect(
    pm: &mut Pixmap,
    x: f32,
    y: f32,
    width: f32,
    height: f32,
    radius: f32,
    fill: RgbaColor,
    border: RgbaColor,
    border_width: f32,
    finish: Finish,
) {
    draw_surface(
        pm,
        x,
        y,
        width,
        height,
        radius,
        fill,
        border,
        border_width,
        None,
        PanelMaterial::Flat,
        finish,
    );
}

#[allow(clippy::too_many_arguments)]
fn draw_surface(
    pm: &mut Pixmap,
    x: f32,
    y: f32,
    width: f32,
    height: f32,
    radius: f32,
    fill: RgbaColor,
    border: RgbaColor,
    border_width: f32,
    image: Option<(&Pixmap, Option<f32>)>,
    material: PanelMaterial,
    finish: Finish,
) {
    let stroke_width = if border_width > 0.0 && border.alpha > 0 {
        border_width
    } else {
        0.0
    };
    let path_x = x;
    let path_y = y;
    let path_width = width.max(1.0);
    let path_height = height.max(1.0);
    let path_radius = radius.max(0.0);
    let Some(path) = rounded_rect_path(path_x, path_y, path_width, path_height, path_radius) else {
        return;
    };
    let mut paint = Paint::default();
    paint.anti_alias = true;
    if fill.alpha > 0 {
        if let Some((image, scale)) = image {
            let scale = scale.unwrap_or_else(|| {
                (path_width / image.width() as f32).max(path_height / image.height() as f32)
            });
            let tx = path_x + (path_width - image.width() as f32 * scale) / 2.0;
            let ty = path_y + (path_height - image.height() as f32 * scale) / 2.0;
            paint.shader = Pattern::new(
                image.as_ref(),
                SpreadMode::Pad,
                FilterQuality::Bilinear,
                f32::from(fill.alpha) / 255.0,
                Transform::from_row(scale, 0.0, 0.0, scale, tx, ty),
            );
        } else if let Some(gradient) = finish.shader(path_x, path_y, path_width, path_height) {
            paint.shader = gradient;
        } else {
            paint.set_color(tiny_color(fill));
        }
        pm.fill_path(
            &path,
            &paint,
            FillRule::Winding,
            Transform::identity(),
            None,
        );
        if material != PanelMaterial::Flat {
            let (highlight, end) = match material {
                PanelMaterial::Liquid => (58, 0.36),
                _ => (27, 0.8),
            };
            if let Some(gradient) = LinearGradient::new(
                Point::from_xy(path_x, path_y),
                Point::from_xy(path_x, path_y + path_height),
                vec![
                    GradientStop::new(0.0, Color::from_rgba8(255, 255, 255, highlight)),
                    GradientStop::new(end, Color::TRANSPARENT),
                    GradientStop::new(1.0, Color::TRANSPARENT),
                ],
                SpreadMode::Pad,
                Transform::identity(),
            ) {
                paint.shader = gradient;
                paint.blend_mode = BlendMode::SourceAtop;
                pm.fill_path(&path, &paint, FillRule::Winding, Transform::identity(), None);
                paint.blend_mode = BlendMode::SourceOver;
            }
        }
    }
    if let Some((color, line)) = finish.highlight {
        // It follows the corners and fades out on them, like an inset shadow of one pixel.
        let inset = stroke_width.max(line) + line * 0.5;
        let (inner, top) = ((path_radius - inset).max(0.0), path_y + inset);
        let width = path_width - inset * 2.0;
        let height = path_height - inset * 2.0;
        if let Some(path) = rounded_rect_path(path_x + inset, top, width, height, inner) {
            let color = tiny_color(color);
            let mut clear = color;
            clear.set_alpha(0.0);
            if let Some(fade) = LinearGradient::new(
                Point::from_xy(0.0, top),
                Point::from_xy(0.0, top + inner.max(line)),
                vec![GradientStop::new(0.0, color), GradientStop::new(1.0, clear)],
                SpreadMode::Pad,
                Transform::identity(),
            ) {
                paint.shader = fade;
                let mut stroke = Stroke::default();
                stroke.width = line;
                pm.stroke_path(&path, &paint, &stroke, Transform::identity(), None);
            }
        }
    }
    if stroke_width > 0.0 {
        let border_inset = stroke_width * 0.5;
        if let Some(border_path) = rounded_rect_path(
            path_x + border_inset,
            path_y + border_inset,
            (path_width - stroke_width).max(1.0),
            (path_height - stroke_width).max(1.0),
            (path_radius - border_inset).max(0.0),
        ) {
            paint.set_color(tiny_color(border));
            let mut stroke = Stroke::default();
            stroke.width = stroke_width;
            pm.stroke_path(&border_path, &paint, &stroke, Transform::identity(), None);
        }
    }
}

/// The shadow around a body of this size and its margin. The body itself stays clear, so the
/// shadow does not tint a translucent panel.
pub(super) fn shadow_backdrop(
    body_width: u32,
    body_height: u32,
    radius: f32,
    shadow: &PanelShadow,
    scale: f32,
) -> Option<(Pixmap, u32)> {
    let inset = (shadow.margin * scale).ceil() as u32;
    let mut result = Pixmap::new(body_width + inset * 2, body_height + inset * 2)?;
    let half_width = body_width as f32 * 0.5;
    let half_height = body_height as f32 * 0.5;
    let radius = radius.min(half_width).min(half_height);
    let inset_f = inset as f32;
    let inner = |start: f32, length: f32| {
        (start + radius).ceil() as usize..(start + length - radius).floor().max(0.0) as usize
    };
    let inner_x = inner(inset_f, body_width as f32);
    let inner_y = inner(inset_f, body_height as f32);
    // (color, offset, sigma, hard), first layer on top as in CSS.
    // Soft themed shadows match macOS Core Animation (`PanelShadowBackdropView` / `CALayer`):
    // `offset = offset_y * scale * 0.5`, `sigma = blur_radius * scale * 0.25`, with
    // Gaussian box-edge falloff `0.5 * erfc(d / (sqrt(2) * sigma))`.
    // Hard shadows (`blur_radius <= 0`) keep the full `offset_y * scale` drop.
    let soft_offset_scale = if shadow.themed { 0.5 } else { 1.0 };
    let sigma_scale = if shadow.themed { 0.25 } else { 0.5 };
    let layer_params = |color: RgbaColor, offset_y: f32, blur_radius: f32| {
        let hard = blur_radius <= 0.0;
        let offset = offset_y * scale * if hard { 1.0 } else { soft_offset_scale };
        let sigma = if hard { 0.0 } else { blur_radius * scale * sigma_scale };
        (color, offset, sigma, hard)
    };
    let top = layer_params(shadow.color, shadow.offset_y, shadow.blur_radius);
    let bottom = shadow
        .contact
        .map(|layer| layer_params(layer.color, layer.offset_y, layer.blur_radius));
    let width = result.width() as usize;
    for (index, pixel) in result.data_mut().chunks_exact_mut(4).enumerate() {
        let (px, py) = (index % width, index / width);
        if inner_x.contains(&px) && inner_y.contains(&py) {
            continue;
        }
        let dx = (px as f32 + 0.5 - inset_f - half_width).abs() - half_width + radius;
        let y = py as f32 + 0.5 - inset_f - half_height;
        let distance = |offset: f32| {
            let dy = (y - offset).abs() - half_height + radius;
            dx.max(0.0).hypot(dy.max(0.0)) + dx.max(dy).min(0.0) - radius
        };
        if distance(0.0) <= 0.0 {
            continue;
        }
        let alpha = |(color, offset, sigma, hard): (RgbaColor, f32, f32, bool)| {
            let distance = distance(offset);
            let coverage = if hard {
                (0.5 - distance).clamp(0.0, 1.0)
            } else if shadow.themed {
                // Gaussian blurred box edge: 0.5 * erfc(d / (sqrt(2) * sigma)).
                0.5 * erfc_approx(distance / (std::f32::consts::SQRT_2 * sigma.max(0.1)))
            } else if distance <= 0.0 {
                1.0
            } else {
                (-0.5 * (distance / sigma).powi(2)).exp()
            };
            color.alpha as f32 * coverage / 255.0
        };
        let top_a = alpha(top);
        let bottom_a = bottom.map_or(0.0, alpha);
        let bottom_color = bottom.map_or(top.0, |layer| layer.0);
        let mixed = |top_c: u8, bottom_c: u8| {
            (top_c as f32 * top_a + bottom_c as f32 * bottom_a * (1.0 - top_a)).round() as u8
        };
        pixel.copy_from_slice(&[
            mixed(top.0.red, bottom_color.red),
            mixed(top.0.green, bottom_color.green),
            mixed(top.0.blue, bottom_color.blue),
            mixed(255, 255),
        ]);
    }
    Some((result, inset))
}

/// Draw a filled symmetric page-navigation chevron (`‹` or `›`) centered in the
/// button rect, matching macOS SF Pro's `13 x 19 px` chevron proportions at 34 px.
#[allow(dead_code, clippy::too_many_arguments)]
pub(super) fn draw_nav_chevron(
    pm: &mut Pixmap,
    x: f32,
    y: f32,
    width: f32,
    height: f32,
    font_size: f32,
    left: bool,
    color: RgbaColor,
) {
    if color.alpha == 0 || width <= 0.0 || height <= 0.0 || font_size <= 0.0 {
        return;
    }
    let w = (font_size * 0.38).min(width * 0.65);
    let h = (font_size * 0.56).min(height * 0.75);
    let arm = (font_size * 0.17).min(w * 0.55);
    if w < 1.0 || h < 1.0 || arm < 0.5 {
        return;
    }
    let cx = x + width * 0.5;
    let cy = y + height * 0.5;
    let half_w = w * 0.5;
    let half_h = h * 0.5;
    let mut pb = PathBuilder::new();
    if left {
        pb.move_to(cx - half_w, cy);
        pb.line_to(cx + half_w - arm, cy - half_h);
        pb.line_to(cx + half_w, cy - half_h);
        pb.line_to(cx - half_w + arm, cy);
        pb.line_to(cx + half_w, cy + half_h);
        pb.line_to(cx + half_w - arm, cy + half_h);
    } else {
        pb.move_to(cx + half_w, cy);
        pb.line_to(cx - half_w + arm, cy - half_h);
        pb.line_to(cx - half_w, cy - half_h);
        pb.line_to(cx + half_w - arm, cy);
        pb.line_to(cx - half_w, cy + half_h);
        pb.line_to(cx - half_w + arm, cy + half_h);
    }
    pb.close();
    let Some(path) = pb.finish() else {
        return;
    };
    let mut paint = Paint::default();
    paint.anti_alias = true;
    paint.set_color(tiny_color(color));
    pm.fill_path(&path, &paint, FillRule::Winding, Transform::identity(), None);
}

/// Total horizontal advance for an inline-correction right arrow slot.
#[allow(dead_code)]
pub(super) fn correction_arrow_slot_width(arrow_size: f32, whole_word: bool) -> f32 {
    let pad = arrow_size * if whole_word { 0.28 } else { 0.14 };
    pad + arrow_size * 0.75 + pad
}

/// Draw a crisp vector inline-correction right arrow (`→`) matching macOS SF Pro's
/// `17 x 14 px` geometry at `arrow_size = 22.56 px`.
#[allow(dead_code, clippy::too_many_arguments)]
pub(super) fn draw_correction_arrow(
    pm: &mut Pixmap,
    x: f32,
    center_y: f32,
    arrow_size: f32,
    whole_word: bool,
    color: RgbaColor,
) {
    if color.alpha == 0 || arrow_size <= 0.0 {
        return;
    }
    let pad = arrow_size * if whole_word { 0.28 } else { 0.14 };
    let arrow_w = arrow_size * 0.75;
    let arrow_h = arrow_size * 0.62;
    let stroke_width = (arrow_size * 0.105).max(1.2);
    let half_sw = stroke_width * 0.5;
    let x0 = x + pad + half_sw;
    let x1 = x + pad + arrow_w - half_sw;
    let head_dx = arrow_h * 0.48;
    let half_h = (arrow_h * 0.5 - half_sw).max(1.0);
    if x1 <= x0 {
        return;
    }
    let mut pb = PathBuilder::new();
    // Shaft
    pb.move_to(x0, center_y);
    pb.line_to(x1, center_y);
    // Arrowhead
    pb.move_to((x1 - head_dx).max(x0), center_y - half_h);
    pb.line_to(x1, center_y);
    pb.line_to((x1 - head_dx).max(x0), center_y + half_h);
    let Some(path) = pb.finish() else {
        return;
    };
    let mut paint = Paint::default();
    paint.anti_alias = true;
    paint.set_color(tiny_color(color));
    let mut stroke = Stroke::default();
    stroke.width = stroke_width;
    stroke.line_cap = LineCap::Round;
    stroke.line_join = LineJoin::Round;
    pm.stroke_path(&path, &paint, &stroke, Transform::identity(), None);
}

fn erfc_approx(x: f32) -> f32 {
    // Abramowitz & Stegun 7.1.26 (max error <= 1.5e-7).
    let z = x.abs();
    let t = 1.0 / (1.0 + 0.3275911 * z);
    let poly = t
        * (0.254829592
            + t * (-0.284496736
                + t * (1.421413741 + t * (-1.453152027 + t * 1.061405429))));
    let r = poly * (-z * z).exp();
    if x >= 0.0 {
        r
    } else {
        2.0 - r
    }
}

fn tiny_color(color: RgbaColor) -> Color {
    Color::from_rgba8(color.red, color.green, color.blue, color.alpha)
}

fn rounded_rect_path(x: f32, y: f32, w: f32, h: f32, r: f32) -> Option<Path> {
    let r = r.min(w * 0.5).min(h * 0.5);
    let k = r * 0.5523;
    let mut pb = PathBuilder::new();
    pb.move_to(x + r, y);
    pb.line_to(x + w - r, y);
    pb.cubic_to(x + w - r + k, y, x + w, y + r - k, x + w, y + r);
    pb.line_to(x + w, y + h - r);
    pb.cubic_to(x + w, y + h - r + k, x + w - r + k, y + h, x + w - r, y + h);
    pb.line_to(x + r, y + h);
    pb.cubic_to(x + r - k, y + h, x, y + h - r + k, x, y + h - r);
    pb.line_to(x, y + r);
    pb.cubic_to(x, y + r - k, x + r - k, y, x + r, y);
    pb.close();
    pb.finish()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn aspect_fill_crops_the_center_and_composites_highlight_alpha() {
        let mut source = Pixmap::new(6, 2).unwrap();
        source.fill(Color::from_rgba8(0, 0, 255, 255));
        for y in 0..2 {
            for x in 2..4 {
                source.pixels_mut()[y * 6 + x] =
                    PremultipliedColorU8::from_rgba(255, 0, 0, 255).unwrap();
            }
        }
        let transparent = RgbaColor {
            red: 0,
            green: 0,
            blue: 0,
            alpha: 0,
        };
        let tint = RgbaColor {
            green: 255,
            alpha: 128,
            ..transparent
        };
        let mut panel = Pixmap::new(2, 2).unwrap();
        draw_surface(
            &mut panel,
            0.0,
            0.0,
            2.0,
            2.0,
            0.0,
            tint,
            transparent,
            0.0,
            Some((&source, None)),
            PanelMaterial::Flat,
            Finish::default(),
        );
        let image = panel.pixel(0, 0).unwrap();
        assert_eq!(
            (image.red(), image.green(), image.blue(), image.alpha()),
            (128, 0, 0, 128)
        );
        draw_rounded_rect(&mut panel, 0.0, 0.0, 2.0, 2.0, 0.0, tint, transparent, 0.0);
        let selected = panel.pixel(0, 0).unwrap();
        assert_eq!(
            (
                selected.red(),
                selected.green(),
                selected.blue(),
                selected.alpha()
            ),
            (64, 128, 0, 192)
        );
    }

    #[test]
    fn center_crop_preserves_image_scale_when_the_hint_width_changes() {
        let mut source = Pixmap::new(12, 6).unwrap();
        source.fill(Color::from_rgba8(0, 0, 255, 255));
        for y in 0..6 {
            for x in 5..7 {
                source.pixels_mut()[y * 12 + x] =
                    PremultipliedColorU8::from_rgba(255, 0, 0, 255).unwrap();
            }
        }
        let fill = RgbaColor {
            red: 0,
            green: 0,
            blue: 0,
            alpha: 255,
        };
        for width in [4, 8] {
            let mut hint = Pixmap::new(width, 2).unwrap();
            draw_surface(
                &mut hint, 0.0, 0.0, width as f32, 2.0, 0.0, fill, fill, 0.0,
                Some((&source, Some(1.0))),
                PanelMaterial::Flat,
                Finish::default(),
            );
            let colors: Vec<_> = (0..width).map(|x| hint.pixel(x, 0).unwrap().red()).collect();
            assert_eq!(&colors[width as usize / 2 - 1..width as usize / 2 + 1], &[255, 255]);
            assert_eq!(colors.iter().filter(|byte| **byte != 0).count(), 2);
        }
    }

    #[test]
    fn material_highlight_preserves_opacity_and_stays_inside_the_surface() {
        let fill = RgbaColor { red: 20, green: 40, blue: 60, alpha: 128 };
        let mut panel = Pixmap::new(40, 40).unwrap();
        PanelBackground::default().draw(&mut panel, None, 10.0, fill, fill, 0.0, None, PanelMaterial::Liquid, Finish::default());
        let highlight = panel.pixel(20, 3).unwrap();
        let base = panel.pixel(20, 30).unwrap();
        assert_eq!((highlight.alpha(), base.alpha()), (128, 128));
        assert!(highlight.red() > base.red());
        assert_eq!(panel.pixel(0, 0).unwrap().alpha(), 0);
    }

    #[test]
    fn a_theme_gradient_and_its_top_light_are_drawn_over_the_solid_color() {
        let color = |red, green, blue| RgbaColor { red, green, blue, alpha: 255 };
        let mut theme = ResolvedImeTheme::default();
        let row = |theme: &ResolvedImeTheme, y| {
            let mut panel = Pixmap::new(60, 40).unwrap();
            let fill = color(0, 0, 255);
            let finish = Finish::panel(theme, 1.0);
            PanelBackground::default()
                .draw(&mut panel, None, 6.0, fill, fill, 0.0, None, PanelMaterial::Flat, finish);
            let pixel = panel.pixel(30, y).unwrap();
            (pixel.red(), pixel.green(), pixel.blue())
        };
        assert_eq!(row(&theme, 20), (0, 0, 255));
        theme.panel.background_gradient = vec![color(200, 0, 0), color(0, 200, 0)];
        let (top, bottom) = (row(&theme, 4), row(&theme, 36));
        assert!(top.0 > 160 && top.1 < 40 && bottom.0 < 40 && bottom.1 > 160, "{top:?} {bottom:?}");
        theme.panel.background_gradient_angle = Some(0.0);
        assert!(row(&theme, 4).1 > 160);
        theme.panel.highlight_color = Some(color(255, 255, 255));
        assert!(row(&theme, 1).2 > 200 && row(&theme, 4).2 == 0);
    }

    #[test]
    fn a_shadow_leaves_the_body_clear_and_shows_both_layers() {
        let layer = |alpha, offset_y, blur_radius| keytao_theme::ShadowLayer {
            color: RgbaColor { red: 0, green: 0, blue: 0, alpha },
            offset_y,
            blur_radius,
        };
        let draw = |layers: &[keytao_theme::ShadowLayer]| {
            let shadow = keytao_theme::resolved_panel_shadow(true, layers).unwrap();
            shadow_backdrop(60, 40, 8.0, &shadow, 1.0).unwrap()
        };
        let (shared, inset) = draw(&[]);
        assert_eq!((inset, shared.width(), shared.height()), (24, 108, 88));
        assert_eq!(shared.pixel(54, 44).unwrap().alpha(), 0);
        assert_eq!(shared.pixel(54, 64).unwrap().alpha(), 40);
        let far = layer(100, 12.0, 32.0);
        let (one, inset) = draw(&[far]);
        let (two, _) = draw(&[far, layer(100, 2.0, 6.0)]);
        assert_eq!(inset, 44);
        let below = |pixmap: &Pixmap, y: u32| pixmap.pixel(74, 44 + 40 + y).unwrap().alpha();
        assert!(below(&two, 0) > below(&one, 0) + 20);
        assert_eq!(below(&two, 30), below(&one, 30));
        assert!(
            below(&one, 30) <= 5,
            "shadow should decay tightly like macOS, got {}",
            below(&one, 30)
        );
        assert!(below(&one, 43) <= 3);

        // At 2x the soft shadow still ends within 44 px, like the macOS panel.
        let shadow = keytao_theme::resolved_panel_shadow(true, &[layer(41, 12.0, 32.0), layer(20, 2.0, 6.0)]).unwrap();
        let (large, inset) = shadow_backdrop(200, 80, 24.0, &shadow, 2.0).unwrap();
        assert_eq!(inset, 88);
        let below_1 = large.pixel(inset + 100, inset + 81).unwrap().alpha();
        let below_44 = large.pixel(inset + 100, inset + 124).unwrap().alpha();
        assert!((35..=50).contains(&below_1), "below_1={below_1}");
        assert!(below_44 <= 2, "below_44={below_44}");

        // Vector chevron and correction arrow draw centered visible pixels.
        let mut icon = Pixmap::new(60, 60).unwrap();
        let fg = RgbaColor {
            red: 20,
            green: 30,
            blue: 40,
            alpha: 255,
        };
        draw_nav_chevron(&mut icon, 2.0, 2.0, 56.0, 56.0, 34.0, false, fg);
        assert!(icon.pixels().iter().filter(|p| p.alpha() > 0).count() > 60);

        let mut arrow = Pixmap::new(40, 30).unwrap();
        draw_correction_arrow(&mut arrow, 2.0, 15.0, 22.56, false, fg);
        assert!(arrow.pixels().iter().filter(|p| p.alpha() > 0).count() > 40);
    }

    #[test]
    fn hard_shadow_uses_full_offset_and_first_layer_composites_over_second() {
        let keycap_hard = keytao_theme::ShadowLayer {
            color: RgbaColor {
                red: 0x94,
                green: 0x89,
                blue: 0x6F,
                alpha: 0xFF,
            },
            offset_y: 4.0,
            blur_radius: 0.0,
        };
        let keycap_soft = keytao_theme::ShadowLayer {
            color: RgbaColor {
                red: 0x35,
                green: 0x33,
                blue: 0x2F,
                alpha: 0x40,
            },
            offset_y: 12.0,
            blur_radius: 22.0,
        };
        let shadow = keytao_theme::resolved_panel_shadow(true, &[keycap_hard, keycap_soft]).unwrap();
        let (pm, inset) = shadow_backdrop(60, 40, 8.0, &shadow, 1.0).unwrap();
        // 3 px below the 40 px body is still inside the 4 px hard shadow.
        let p = pm.pixel(inset + 30, inset + 40 + 3).unwrap();
        assert_eq!(
            (p.red(), p.green(), p.blue(), p.alpha()),
            (0x94, 0x89, 0x6F, 0xFF),
            "layer 0 hard shadow must stay full 4px and sit on top of layer 1"
        );
        // 6 px below the body is past the 4 px hard shadow, showing only the soft layer.
        let below = pm.pixel(inset + 30, inset + 40 + 6).unwrap();
        assert!(below.alpha() > 0 && below.alpha() < 0x80);
    }

    #[test]
    fn bundled_pictures_load_and_missing_file_falls_back_to_plain_background() {
        let dir = std::env::temp_dir().join(format!(
            "keytao-bg-test-{}",
            std::process::id()
        ));
        let bg_dir = dir.join("theme-backgrounds");
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&bg_dir).unwrap();
        let theme_yaml = dir.join("theme.yaml");

        // Write a tiny valid 4x4 bright green PNG for one of the 12 new built-in ids.
        let mut src = Pixmap::new(4, 4).unwrap();
        src.fill(Color::from_rgba8(10, 220, 40, 255));
        let png = src.encode_png().unwrap();
        fs::write(bg_dir.join("ridge-day-panel.png"), &png).unwrap();

        let plain = RgbaColor {
            red: 200,
            green: 20,
            blue: 30,
            alpha: 255,
        };
        let mut bg = PanelBackground::default();
        let img = bg.image(Some("ridge-day-panel"), || Some(theme_yaml.clone()));
        assert!(img.is_some(), "new built-in id ridge-day-panel must load");

        let mut loaded = Pixmap::new(16, 16).unwrap();
        draw_surface(
            &mut loaded,
            0.0,
            0.0,
            16.0,
            16.0,
            0.0,
            plain,
            plain,
            0.0,
            img.map(|i| (i, None)),
            PanelMaterial::Flat,
            Finish::default(),
        );
        let px = loaded.pixel(8, 8).unwrap();
        assert!(px.green() > 200 && px.red() < 30, "expected loaded PNG, got {px:?}");

        // Missing file for a valid built-in id must fall back to the theme's plain background.
        let missing = bg.image(Some("sky-night-panel"), || Some(theme_yaml.clone()));
        assert!(missing.is_none());
        let mut fallback = Pixmap::new(16, 16).unwrap();
        draw_surface(
            &mut fallback,
            0.0,
            0.0,
            16.0,
            16.0,
            0.0,
            plain,
            plain,
            0.0,
            missing.map(|i| (i, None)),
            PanelMaterial::Flat,
            Finish::default(),
        );
        let px = fallback.pixel(8, 8).unwrap();
        assert_eq!((px.red(), px.green(), px.blue(), px.alpha()), (200, 20, 30, 255));
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn bundled_jpeg_backgrounds_decode_cleanly() {
        let cases: &[(&str, &[u8], u32, u32)] = &[
            ("ridge-day", include_bytes!("../backgrounds/ridge-day.jpg"), 1200, 900),
            ("ridge-day-panel", include_bytes!("../backgrounds/ridge-day-panel.jpg"), 600, 828),
            ("ridge-night", include_bytes!("../backgrounds/ridge-night.jpg"), 1200, 900),
            ("ridge-night-panel", include_bytes!("../backgrounds/ridge-night-panel.jpg"), 600, 828),
            ("sky-day", include_bytes!("../backgrounds/sky-day.jpg"), 1200, 900),
            ("sky-day-panel", include_bytes!("../backgrounds/sky-day-panel.jpg"), 1200, 324),
            ("sky-night", include_bytes!("../backgrounds/sky-night.jpg"), 1200, 900),
            ("sky-night-panel", include_bytes!("../backgrounds/sky-night-panel.jpg"), 1200, 324),
            ("leaves-day", include_bytes!("../backgrounds/leaves-day.jpg"), 1200, 900),
            ("leaves-day-panel", include_bytes!("../backgrounds/leaves-day-panel.jpg"), 1128, 324),
            ("leaves-night", include_bytes!("../backgrounds/leaves-night.jpg"), 1200, 900),
            ("leaves-night-panel", include_bytes!("../backgrounds/leaves-night-panel.jpg"), 1152, 324),
        ];
        for &(id, bytes, width, height) in cases {
            let pm = decode_baseline_jpeg(bytes)
                .unwrap_or_else(|| panic!("failed to decode {id}.jpg"));
            assert_eq!((pm.width(), pm.height()), (width, height), "{id}");
            assert_eq!(pm.pixel(width / 2, height / 2).unwrap().alpha(), 255, "{id}");
        }
        assert!(decode_baseline_jpeg(b"\xff\xd8\xff\xd9").is_none());
        assert!(decode_baseline_jpeg(b"not a jpeg").is_none());
    }

    #[test]
    fn jpeg_with_a_growing_dc_value_does_not_overflow() {
        let mut counts = [0u8; 16];
        counts[0] = 1;
        let mut jpg = vec![0xff, 0xd8, 0xff, 0xdb, 0, 131, 0x10];
        jpg.extend([0xff; 128]); // 16-bit quantization table, every entry 65535
        for (table, symbol) in [(0x00, 11), (0x10, 0)] {
            jpg.extend([0xff, 0xc4, 0, 20, table]);
            jpg.extend(counts);
            jpg.push(symbol);
        }
        jpg.extend([0xff, 0xc0, 0, 11, 8, 0x03, 0x20, 0x06, 0x40, 1, 1, 0x11, 0]);
        jpg.extend([0xff, 0xda, 0, 8, 1, 1, 0, 0, 63, 0]);
        // 20,000 blocks, each "+2047, end of block": 0_11111111111_0.
        let bits: Vec<u8> = "0111111111110".repeat(20_000).bytes().map(|bit| bit - b'0').collect();
        for chunk in bits.chunks(8) {
            let byte = chunk.iter().fold(0, |byte, bit| (byte << 1) | bit) << (8 - chunk.len());
            jpg.push(byte);
            if byte == 0xff {
                jpg.push(0);
            }
        }
        assert!(decode_baseline_jpeg(&jpg).is_some());
    }

    #[test]
    fn mode_hint_only_uses_panel_picture_gradient_and_material_when_following_panel() {
        let ridge = keytao_theme::source::parse_theme_source_json(include_str!(
            "../presets/ridge.json"
        ))
        .unwrap();
        let sky = keytao_theme::source::parse_theme_source_json(include_str!(
            "../presets/sky.json"
        ))
        .unwrap();
        for scheme in [
            keytao_theme::EffectiveColorScheme::Light,
            keytao_theme::EffectiveColorScheme::Dark,
        ] {
            let ridge_resolved = keytao_theme::source::resolve_theme_source(&ridge, scheme);
            assert!(!ridge_resolved.mode_hint_follows_panel());
            assert_eq!(mode_hint_background_image(&ridge_resolved), None);
            assert_eq!(mode_hint_material(&ridge_resolved), PanelMaterial::Flat);
            let ridge_finish = Finish::mode_hint(&ridge_resolved, 1.0);
            assert!(ridge_finish.stops.is_empty() && ridge_finish.highlight.is_none());

            let sky_resolved = keytao_theme::source::resolve_theme_source(&sky, scheme);
            assert!(sky_resolved.mode_hint_follows_panel());
            assert_eq!(
                mode_hint_background_image(&sky_resolved),
                sky_resolved.panel.background_image.as_deref()
            );
            assert_eq!(mode_hint_material(&sky_resolved), sky_resolved.panel.material);
            let sky_finish = Finish::mode_hint(&sky_resolved, 1.0);
            assert!(sky_finish.highlight.is_some());
        }
    }
}
