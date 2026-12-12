// Writes every Wisp sound pack's call cues as 24 kHz mono float WAVs, straight
// from wisp-audio's own synthesis. Run through render.sh.
use std::io::Write;
use wisp_audio::{SoundCue, synthesize_pack_cue, CUE_SAMPLE_RATE};

fn write_f32_wav(path: &std::path::Path, samples: &[f32]) {
    let data_len = (samples.len() * 4) as u32;
    let mut f = std::fs::File::create(path).unwrap();
    f.write_all(b"RIFF").unwrap();
    f.write_all(&(36 + data_len).to_le_bytes()).unwrap();
    f.write_all(b"WAVEfmt ").unwrap();
    f.write_all(&16u32.to_le_bytes()).unwrap();
    f.write_all(&3u16.to_le_bytes()).unwrap(); // IEEE float
    f.write_all(&1u16.to_le_bytes()).unwrap();
    f.write_all(&CUE_SAMPLE_RATE.to_le_bytes()).unwrap();
    f.write_all(&(CUE_SAMPLE_RATE * 4).to_le_bytes()).unwrap();
    f.write_all(&4u16.to_le_bytes()).unwrap();
    f.write_all(&32u16.to_le_bytes()).unwrap();
    f.write_all(b"data").unwrap();
    f.write_all(&data_len.to_le_bytes()).unwrap();
    for s in samples { f.write_all(&s.to_le_bytes()).unwrap(); }
}

fn main() {
    let out = std::path::PathBuf::from(std::env::args().nth(1).expect("out dir"));
    let cues = [
        (SoundCue::CallStart, "call_start"), (SoundCue::ConnectingLoop, "connecting_loop"),
        (SoundCue::Connect, "connect"), (SoundCue::HangUp, "hang_up"),
        (SoundCue::ToolLook, "tool_look"), (SoundCue::ToolOpen, "tool_open"),
        (SoundCue::ToolSteer, "tool_steer"), (SoundCue::ToolStep, "tool_step"),
    ];
    for pack in ["breath_ping", "crystal_glass", "warm_analog", "aurora_pulse", "velvet_bell"] {
        let dir = out.join(pack);
        std::fs::create_dir_all(&dir).unwrap();
        for (cue, name) in cues {
            let s = synthesize_pack_cue(pack, cue);
            let peak = s.iter().fold(0f32, |m, v| m.max(v.abs()));
            println!("{pack}/{name}: {} samples ({:.3} s) peak {:.4} first {:.6} last {:.6}", s.len(), s.len() as f64 / 24000.0, peak, s.first().unwrap_or(&0.0), s.last().unwrap_or(&0.0));
            write_f32_wav(&dir.join(format!("{name}.wav")), &s);
        }
    }
}
