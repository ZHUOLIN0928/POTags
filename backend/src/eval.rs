use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct EvaluationBox { pub x: f32, pub y: f32, pub width: f32, pub height: f32, pub label: String }

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DetectionEvaluation { pub true_positive: usize, pub false_positive: usize, pub false_negative: usize, pub precision: f32, pub recall: f32, pub f1: f32 }

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct FacePair { pub left: Vec<f32>, pub right: Vec<f32>, pub same_person: bool }

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct FaceVerificationEvaluation { pub true_positive: usize, pub false_positive: usize, pub true_negative: usize, pub false_negative: usize, pub accuracy: f32, pub precision: f32, pub recall: f32 }

pub fn evaluate_detections(predicted: &[EvaluationBox], truth: &[EvaluationBox], iou_threshold: f32) -> DetectionEvaluation {
    let mut matched = vec![false; truth.len()]; let mut true_positive = 0;
    for prediction in predicted {
        let candidate = truth.iter().enumerate().filter(|(index, target)| !matched[*index] && target.label == prediction.label).map(|(index, target)| (index, iou(prediction, target))).max_by(|a, b| a.1.total_cmp(&b.1));
        if let Some((index, overlap)) = candidate { if overlap >= iou_threshold { matched[index] = true; true_positive += 1; } }
    }
    let false_positive = predicted.len().saturating_sub(true_positive); let false_negative = truth.len().saturating_sub(true_positive);
    let precision = ratio(true_positive, true_positive + false_positive); let recall = ratio(true_positive, true_positive + false_negative); let f1 = if precision + recall == 0.0 { 0.0 } else { 2.0 * precision * recall / (precision + recall) };
    DetectionEvaluation { true_positive, false_positive, false_negative, precision, recall, f1 }
}

pub fn cosine_similarity(lhs: &[f32], rhs: &[f32]) -> Option<f32> {
    if lhs.len() != rhs.len() || lhs.is_empty() { return None; }
    let dot: f32 = lhs.iter().zip(rhs).map(|(a, b)| a * b).sum(); let left: f32 = lhs.iter().map(|v| v * v).sum::<f32>().sqrt(); let right: f32 = rhs.iter().map(|v| v * v).sum::<f32>().sqrt();
    if left == 0.0 || right == 0.0 { None } else { Some(dot / (left * right)) }
}

pub fn evaluate_face_pairs(pairs: &[FacePair], threshold: f32) -> FaceVerificationEvaluation {
    let mut true_positive = 0;
    let mut false_positive = 0;
    let mut true_negative = 0;
    let mut false_negative = 0;
    for pair in pairs {
        let matched = cosine_similarity(&pair.left, &pair.right).is_some_and(|score| score >= threshold);
        match (pair.same_person, matched) {
            (true, true) => true_positive += 1,
            (false, true) => false_positive += 1,
            (false, false) => true_negative += 1,
            (true, false) => false_negative += 1,
        }
    }
    let total = true_positive + false_positive + true_negative + false_negative;
    FaceVerificationEvaluation {
        true_positive,
        false_positive,
        true_negative,
        false_negative,
        accuracy: ratio(true_positive + true_negative, total),
        precision: ratio(true_positive, true_positive + false_positive),
        recall: ratio(true_positive, true_positive + false_negative),
    }
}

pub fn character_error_rate(reference: &str, recognized: &str) -> f32 {
    let reference: Vec<char> = reference.chars().collect();
    let recognized: Vec<char> = recognized.chars().collect();
    if reference.is_empty() { return if recognized.is_empty() { 0.0 } else { 1.0 }; }
    levenshtein_chars(&reference, &recognized) as f32 / reference.len() as f32
}

pub fn normalized_text_similarity(lhs: &str, rhs: &str) -> f32 {
    let left = normalize(lhs); let right = normalize(rhs); if left == right { return 1.0; }
    let distance = levenshtein(&left, &right) as f32; let length = left.chars().count().max(right.chars().count()).max(1) as f32; (1.0 - distance / length).max(0.0)
}

fn normalize(value: &str) -> String { value.chars().filter(|c| !c.is_whitespace() && !"，。！？,.!?;；:：".contains(*c)).flat_map(char::to_lowercase).collect() }
fn ratio(numerator: usize, denominator: usize) -> f32 { if denominator == 0 { 0.0 } else { numerator as f32 / denominator as f32 } }
fn levenshtein(lhs: &str, rhs: &str) -> usize { let left: Vec<char> = lhs.chars().collect(); let right: Vec<char> = rhs.chars().collect(); levenshtein_chars(&left, &right) }
fn levenshtein_chars(lhs: &[char], rhs: &[char]) -> usize { let mut previous: Vec<usize> = (0..=rhs.len()).collect(); for (i, left) in lhs.iter().enumerate() { let mut current = vec![i + 1]; for (j, right) in rhs.iter().enumerate() { current.push(if left == right { previous[j] } else { 1 + previous[j].min(previous[j + 1]).min(current[j]) }); } previous = current; } previous[rhs.len()] }

fn iou(lhs: &EvaluationBox, rhs: &EvaluationBox) -> f32 { let left = lhs.x.max(rhs.x); let top = lhs.y.max(rhs.y); let right = (lhs.x + lhs.width).min(rhs.x + rhs.width); let bottom = (lhs.y + lhs.height).min(rhs.y + rhs.height); let intersection = (right - left).max(0.0) * (bottom - top).max(0.0); let union = lhs.width * lhs.height + rhs.width * rhs.height - intersection; if union <= 0.0 { 0.0 } else { intersection / union } }

#[cfg(test)]
mod tests {
    use super::*;
    #[test] fn detection_metrics_are_reproducible() { let predicted = vec![EvaluationBox{x:0.1,y:0.1,width:0.4,height:0.4,label:"face".into()}]; let truth = vec![EvaluationBox{x:0.12,y:0.12,width:0.4,height:0.4,label:"face".into()}]; let result = evaluate_detections(&predicted,&truth,0.5); assert_eq!(result.true_positive,1); assert_eq!(result.f1,1.0); }
    #[test] fn face_and_ocr_metrics_are_stable() { assert!(cosine_similarity(&[1.0,0.0], &[0.99,0.01]).unwrap() > 0.99); assert!(normalized_text_similarity("环岛路 木栈道", "环岛路木栈道") > 0.99); }
}
