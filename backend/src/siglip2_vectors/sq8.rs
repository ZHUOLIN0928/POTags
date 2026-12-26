//! SQ8 quantized matrix storage and multi-threaded Accelerate vDSP SIMD top-K scanning.
use std::collections::BinaryHeap;

const VDSP_MIN_DIM: usize = 16;

#[cfg(target_os = "macos")]
mod accelerate {
    use std::ffi::{c_long, c_ulong};
    extern "C" {
        fn vDSP_dotpr(a: *const f32, ia: c_long, b: *const f32, ib: c_long, c: *mut f32, n: c_ulong);
        fn vDSP_vfltu8(a: *const u8, ia: c_long, c: *mut f32, ic: c_long, n: c_ulong);
    }
    #[inline]
    pub fn dotpr(a: &[f32], b: &[f32]) -> f32 {
        let mut out = 0.0f32;
        // SAFETY: caller guarantees a.len() == b.len() and both slices are valid for n elements.
        unsafe { vDSP_dotpr(a.as_ptr(), 1, b.as_ptr(), 1, &mut out, a.len() as c_ulong) };
        out
    }
    #[inline]
    pub fn u8_to_f32(src: &[u8], dst: &mut [f32]) {
        // SAFETY: caller guarantees src.len() == dst.len().
        unsafe { vDSP_vfltu8(src.as_ptr(), 1, dst.as_mut_ptr(), 1, src.len() as c_ulong) };
    }
}

/// 每向量仿射 SQ8 紧致矩阵（`u8` 码字 + `min`/`scale`），768 维常驻内存约为 `f32` 的 1/3.96。
#[derive(Clone)]
pub(crate) struct Sq8Matrix {
    dim: usize,
    pub(crate) codes: Vec<u8>,
    pub(crate) min_vals: Vec<f32>,
    pub(crate) scales: Vec<f32>,
}

impl Sq8Matrix {
    pub fn new(dim: usize, est_rows: usize) -> Self {
        Self {
            dim,
            codes: Vec::with_capacity(est_rows.saturating_mul(dim)),
            min_vals: Vec::with_capacity(est_rows),
            scales: Vec::with_capacity(est_rows),
        }
    }

    pub(crate) fn len(&self) -> usize {
        self.scales.len()
    }

    fn quantize_into(vals: &[f32], dst: &mut [u8]) -> (f32, f32) {
        let (mut min_v, mut max_v) = (f32::INFINITY, f32::NEG_INFINITY);
        for &raw in vals {
            let v = if raw.is_finite() { raw } else { 0.0 };
            min_v = min_v.min(v);
            max_v = max_v.max(v);
        }
        let span = max_v - min_v;
        if !min_v.is_finite() || !max_v.is_finite() || span <= 1e-12 {
            dst.fill(0);
            return (if min_v.is_finite() { min_v } else { 0.0 }, 0.0);
        }
        let inv = 255.0 / span;
        for (out, &raw) in dst.iter_mut().zip(vals) {
            let v = if raw.is_finite() { raw } else { 0.0 };
            *out = ((v - min_v) * inv).round().clamp(0.0, 255.0) as u8;
        }
        (min_v, span / 255.0)
    }

    pub fn push_slice(&mut self, vals: &[f32]) {
        let start = self.codes.len();
        self.codes.resize(start + self.dim, 0);
        let (min_v, scale) = Self::quantize_into(vals, &mut self.codes[start..start + self.dim]);
        self.min_vals.push(min_v);
        self.scales.push(scale);
    }

    pub fn push_blob(&mut self, blob: &[u8], scratch: &mut Vec<f32>) {
        decode_blob_into(blob, scratch);
        self.push_slice(scratch);
    }

    pub fn set_blob(&mut self, idx: usize, blob: &[u8], scratch: &mut Vec<f32>) {
        decode_blob_into(blob, scratch);
        let start = idx * self.dim;
        let (min_v, scale) = Self::quantize_into(scratch, &mut self.codes[start..start + self.dim]);
        self.min_vals[idx] = min_v;
        self.scales[idx] = scale;
    }

    pub fn dequantize_row(&self, idx: usize, out: &mut [f32]) {
        let (min_v, scale) = (self.min_vals[idx], self.scales[idx]);
        if scale == 0.0 {
            out.fill(min_v);
            return;
        }
        let row = &self.codes[idx * self.dim..(idx + 1) * self.dim];
        #[cfg(target_os = "macos")]
        if self.dim >= VDSP_MIN_DIM {
            accelerate::u8_to_f32(row, out);
            for v in out.iter_mut() {
                *v = min_v + scale * *v;
            }
            return;
        }
        for (dst, &q) in out.iter_mut().zip(row) {
            *dst = min_v + scale * (q as f32);
        }
    }

    #[inline]
    pub fn dot_row(&self, idx: usize, query: &[f32], query_sum: f32, scratch: &mut [f32]) -> f32 {
        let (min_v, scale) = (self.min_vals[idx], self.scales[idx]);
        if scale == 0.0 {
            return min_v * query_sum;
        }
        let row = &self.codes[idx * self.dim..(idx + 1) * self.dim];
        #[cfg(target_os = "macos")]
        if self.dim >= VDSP_MIN_DIM {
            accelerate::u8_to_f32(row, scratch);
            return min_v * query_sum + scale * accelerate::dotpr(query, scratch);
        }
        let _ = scratch;
        let acc: f32 = query.iter().zip(row).map(|(q, &r)| q * (r as f32)).sum();
        min_v * query_sum + scale * acc
    }
}

#[inline]
pub(crate) fn decode_blob_into(blob: &[u8], out: &mut Vec<f32>) {
    out.clear();
    out.reserve(blob.len() / 4);
    for chunk in blob.chunks_exact(4) {
        out.push(f32::from_le_bytes([chunk[0], chunk[1], chunk[2], chunk[3]]));
    }
}

pub fn encode_f32_blob(vec: &[f32]) -> Vec<u8> {
    let mut bytes = Vec::with_capacity(vec.len() * 4);
    for &v in vec {
        bytes.extend_from_slice(&v.to_le_bytes());
    }
    bytes
}

pub fn decode_f32_blob(blob: &[u8]) -> Vec<f32> {
    blob.chunks_exact(4)
        .map(|chunk| f32::from_le_bytes([chunk[0], chunk[1], chunk[2], chunk[3]]))
        .collect()
}

#[inline]
pub fn dot_product(a: &[f32], b: &[f32]) -> f32 {
    if a.len() != b.len() || a.is_empty() {
        return 0.0;
    }
    #[cfg(target_os = "macos")]
    if a.len() >= VDSP_MIN_DIM {
        return accelerate::dotpr(a, b);
    }
    let (a4, a_tail) = a.as_chunks::<4>();
    let (b4, b_tail) = b.as_chunks::<4>();
    let mut sums = [0.0f32; 4];
    for (x, y) in a4.iter().zip(b4) {
        sums[0] += x[0] * y[0];
        sums[1] += x[1] * y[1];
        sums[2] += x[2] * y[2];
        sums[3] += x[3] * y[3];
    }
    let mut total = (sums[0] + sums[1]) + (sums[2] + sums[3]);
    for (x, y) in a_tail.iter().zip(b_tail) {
        total += x * y;
    }
    total
}

#[inline]
pub fn dot_product_le_bytes(query: &[f32], blob: &[u8]) -> f32 {
    if blob.len() != std::mem::size_of_val(query) {
        return 0.0;
    }
    let (queries, query_tail) = query.as_chunks::<4>();
    let (blocks, byte_tail) = blob.as_chunks::<16>();
    let mut sums = [0.0f32; 4];
    for (q, block) in queries.iter().zip(blocks) {
        let (lanes, _) = block.as_chunks::<4>();
        for i in 0..4 {
            sums[i] += q[i] * f32::from_le_bytes(lanes[i]);
        }
    }
    let mut sum = (sums[0] + sums[1]) + (sums[2] + sums[3]);
    for (q, bytes) in query_tail.iter().zip(byte_tail.as_chunks::<4>().0) {
        sum += q * f32::from_le_bytes(*bytes);
    }
    sum
}

#[derive(Clone, Copy)]
struct MinHeapItem {
    score: f32,
    idx: usize,
}

impl PartialEq for MinHeapItem {
    fn eq(&self, other: &Self) -> bool {
        self.score.total_cmp(&other.score).is_eq() && self.idx == other.idx
    }
}

impl Eq for MinHeapItem {}

impl PartialOrd for MinHeapItem {
    fn partial_cmp(&self, other: &Self) -> Option<std::cmp::Ordering> {
        Some(self.cmp(other))
    }
}

impl Ord for MinHeapItem {
    fn cmp(&self, other: &Self) -> std::cmp::Ordering {
        // Reversed so BinaryHeap pops the lowest score (and largest idx on tie).
        other.score.total_cmp(&self.score).then_with(|| self.idx.cmp(&other.idx))
    }
}

#[inline]
fn push_bounded(heap: &mut BinaryHeap<MinHeapItem>, item: MinHeapItem, cap: usize) {
    if cap == 0 {
        return;
    }
    if heap.len() < cap {
        heap.push(item);
    } else if let Some(mut worst) = heap.peek_mut() {
        if item < *worst {
            *worst = item;
        }
    }
}

fn scan_range(
    sq8: &Sq8Matrix,
    start: usize,
    end: usize,
    query_vec: &[f32],
    query_sum: f32,
    coarse_floor: f32,
    coarse_k: usize,
) -> (f64, f64, BinaryHeap<MinHeapItem>) {
    let mut scratch = vec![0.0f32; query_vec.len()];
    let mut heap = BinaryHeap::with_capacity(coarse_k.saturating_add(1));
    let mut sum = 0.0f64;
    let mut sum_sq = 0.0f64;
    for idx in start..end {
        let score = sq8.dot_row(idx, query_vec, query_sum, &mut scratch);
        sum += score as f64;
        sum_sq += (score as f64) * (score as f64);
        if score >= coarse_floor {
            push_bounded(&mut heap, MinHeapItem { score, idx }, coarse_k);
        }
    }
    (sum, sum_sq, heap)
}

pub(crate) fn scan_sq8_matrix(
    asset_ids: &[String],
    sq8: &Sq8Matrix,
    query_vec: &[f32],
    min_score: f32,
    top_k: usize,
) -> (Vec<String>, f32, f32) {
    let n = asset_ids.len().min(sq8.len());
    if n == 0 || top_k == 0 {
        return (Vec::new(), 0.0, 0.0);
    }
    let query_sum: f32 = query_vec.iter().copied().sum();
    let query_norm = dot_product(query_vec, query_vec).sqrt();
    let margin = if query_norm.is_finite() { (0.02 * query_norm).max(1e-4) } else { 0.0 };
    let coarse_floor = min_score - margin;
    let coarse_k = top_k.saturating_add((top_k / 2).clamp(32, 80)).min(n);

    let threads = if n >= 4096 {
        std::thread::available_parallelism()
            .map(|p| p.get())
            .unwrap_or(4)
            .clamp(1, 4)
    } else {
        1
    };

    let (sum, sum_sq, merged_heap) = if threads <= 1 {
        scan_range(sq8, 0, n, query_vec, query_sum, coarse_floor, coarse_k)
    } else {
        let chunk_size = n.div_ceil(threads);
        let parts = std::thread::scope(|s| {
            let mut handles = Vec::with_capacity(threads);
            let mut start = 0usize;
            while start < n {
                let end = (start + chunk_size).min(n);
                handles.push(s.spawn(move || {
                    scan_range(sq8, start, end, query_vec, query_sum, coarse_floor, coarse_k)
                }));
                start = end;
            }
            handles
                .into_iter()
                .map(|h| h.join().unwrap_or_else(|_| (0.0, 0.0, BinaryHeap::new())))
                .collect::<Vec<_>>()
        });
        let mut total_sum = 0.0f64;
        let mut total_sum_sq = 0.0f64;
        let mut merged = BinaryHeap::with_capacity(coarse_k.saturating_add(1));
        for (s, ss, heap) in parts {
            total_sum += s;
            total_sum_sq += ss;
            for item in heap {
                push_bounded(&mut merged, item, coarse_k);
            }
        }
        (total_sum, total_sum_sq, merged)
    };

    let mut top = merged_heap.into_vec();
    top.sort_by(|a, b| b.score.total_cmp(&a.score).then_with(|| a.idx.cmp(&b.idx)));
    let mean = (sum / n as f64) as f32;
    let var = (sum_sq / n as f64 - (sum / n as f64).powi(2)).max(0.0);
    let ids = top.into_iter().map(|it| asset_ids[it.idx].clone()).collect();
    (ids, mean, var.sqrt() as f32)
}
