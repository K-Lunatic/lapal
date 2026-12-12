#!/usr/bin/env python3
"""Local, post-recording Cohere Transcribe 2 adapter. Writes timed lines as JSON."""
import json
import sys


def lines_from_words(words, offset):
    lines = []
    current = None
    for word in words:
        times = word.get("timestamp")
        if not times or times[0] is None or times[1] is None or times[1] <= times[0]:
            continue
        start, end = offset + float(times[0]), offset + float(times[1])
        piece = word["text"].strip()
        if not piece:
            continue
        if current and end - current["start"] > 15:
            lines.append(current)
            current = None
        if current is None:
            current = {"start": start, "end": end, "text": piece}
        else:
            current["end"] = end
            current["text"] += ("" if piece[0] in ",.!?。" else " ") + piece
        if piece[-1] in ".!?。":
            lines.append(current)
            current = None
    if current:
        lines.append(current)
    return lines


def main():
    if len(sys.argv) < 4 or len(sys.argv[2:]) % 2:
        raise SystemExit("usage: cohere_transcribe.py language audio-path offset [audio-path offset ...]")
    from transformers import AutoModelForSpeechSeq2Seq, AutoProcessor
    import torch

    model_id = "CohereLabs/cohere-transcribe-2.0"
    processor = AutoProcessor.from_pretrained(model_id)
    model = AutoModelForSpeechSeq2Seq.from_pretrained(model_id, device_map="auto")
    lines = []
    with torch.inference_mode():
        for path, offset in zip(sys.argv[2::2], sys.argv[3::2]):
            inputs = processor.apply_transcription_request(path, language=sys.argv[1]).to(model.device, dtype=model.dtype)
            outputs = model.generate(**inputs, return_alignment_logits=True)
            transcript = processor.decode(outputs.sequences, skip_special_tokens=True)
            aligned = processor.align_word_timestamps(
                transcript, outputs.alignment_logits, inputs["attention_mask"],
                language=sys.argv[1], audio_chunk_index=inputs["audio_chunk_index"]
            )
            words = aligned[0]["chunks"] if isinstance(aligned, list) else aligned["chunks"]
            lines.extend(lines_from_words(words, float(offset)))
    json.dump(lines, sys.stdout, ensure_ascii=False)


if __name__ == "__main__":
    main()
