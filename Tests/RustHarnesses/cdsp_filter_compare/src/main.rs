// Reference-output generator for DSPMonitor's Swift filter audit.
//
// Reads raw little-endian f64 samples (mono), runs a camilladsp filter chosen
// via CLI arg, writes the resulting samples back as raw little-endian f64.
//
// Modes:
//   biquad   <a1> <a2> <b0> <b1> <b2> <samplerate> <chunk_size> <input> <output>
//   gain     <gain_db> <inverted:0|1> <mute:0|1> <chunk_size> <input> <output>
//   volume   <current_volume_db> <mute:0|1> <samplerate> <chunk_size> <input> <output>
//            (ramp_time_ms is hardcoded to 0 — both ends use instant gain
//             update so the test can compare bit-for-bit without ramp state.)
//   loudness <current_volume_db> <reference_level_db> <high_boost_db> <low_boost_db>
//            <attenuate_mid:0|1> <samplerate> <chunk_size> <input> <output>
//   filter_json <filter_json> <samplerate> <chunk_size> <input> <output>
//            (Biquad or Conv filter config; DSPMonitor only)

use camillalib::CamillaFloat;
use camillalib::ProcessingParameters;
use camillalib::audiochunk::AudioChunk;
use camillalib::config::{self, LoudnessFader, LoudnessParameters};
use camillalib::filters::Filter;
use camillalib::filters::basicfilters::{Gain, Volume};
use camillalib::filters::biquad::{Biquad, BiquadCoefficients};
use camillalib::filters::fftconv::FftConv;
use camillalib::filters::loudness::Loudness;
use camillalib::pipeline::Pipeline;
use camillalib::processors::Processor;
use camillalib::processors::compressor::Compressor;
use camillalib::processors::noisegate::NoiseGate;
use camillalib::processors::race::RACE;
use std::collections::HashMap;
use std::sync::Arc;

use std::convert::TryInto;
use std::fs::File;
use std::io::{BufReader, BufWriter, Read, Write};

const BPS: usize = 8;

fn read_f64(path: &str) -> Vec<f64> {
    let mut buf = [0u8; BPS];
    let mut out = Vec::new();
    let mut r = BufReader::new(File::open(path).expect("open input"));
    while r.read(&mut buf).unwrap() == BPS {
        out.push(f64::from_le_bytes(buf.as_slice().try_into().unwrap()));
    }
    out
}

fn write_f64(path: &str, data: &[f64]) {
    let mut w = BufWriter::new(File::create(path).expect("create output"));
    for v in data {
        w.write_all(&v.to_le_bytes()).unwrap();
    }
}

fn run_filter<F: Filter + ?Sized>(filter: &mut F, input: Vec<f64>, chunk_size: usize) -> Vec<f64> {
    let mut samples = input;
    for chunk in samples.chunks_mut(chunk_size) {
        filter.process_waveform(chunk);
    }
    samples
}

fn run_filter_slice<F: Filter + ?Sized>(filter: &mut F, samples: &mut [f64], chunk_size: usize) {
    for chunk in samples.chunks_mut(chunk_size) {
        filter.process_waveform(chunk);
    }
}

const PRE_FREQS: [f64; 16] = [
    120.0, 220.0, 350.0, 500.0, 700.0, 900.0, 1200.0, 1600.0,
    1800.0, 2200.0, 2800.0, 3200.0, 3800.0, 4500.0, 6200.0, 8000.0,
];
const PRE_QS: [f64; 16] = [
    0.70, 0.75, 0.80, 0.90, 1.00, 1.10, 0.95, 1.05,
    1.10, 0.90, 0.95, 1.00, 0.85, 0.80, 0.75, 0.70,
];
const POST_FREQS: [f64; 16] = [
    140.0, 260.0, 400.0, 560.0, 760.0, 980.0, 1300.0, 1700.0,
    2100.0, 2500.0, 3000.0, 3600.0, 4200.0, 5200.0, 6800.0, 9200.0,
];
const POST_QS: [f64; 16] = [
    0.72, 0.78, 0.83, 0.92, 1.02, 1.08, 0.98, 1.06,
    1.00, 0.94, 0.92, 0.88, 0.84, 0.80, 0.76, 0.72,
];

fn build_biquad_filter(freq: f64, q: f64) -> config::Filter {
    config::Filter::Biquad {
        description: None,
        parameters: config::BiquadParameters::Peaking(config::PeakingWidth::Q {
            freq,
            q,
            gain: 1.5,
        }),
    }
}

fn build_conv_filter(length: usize) -> config::Filter {
    let mut values = Vec::with_capacity(length);
    let pi = std::f64::consts::PI;
    for idx in 0..length {
        let x = idx as f64 - (length as f64 - 1.0) * 0.5;
        let sinc = if x == 0.0 {
            1.0
        } else {
            (pi * x).sin() / (pi * x)
        };
        values.push(sinc);
    }
    config::Filter::Conv {
        description: None,
        parameters: config::ConvParameters::Values { values },
    }
}

fn build_camilladsp_pipeline(
    chunksize: usize,
    multithreaded: bool,
    conv_lengths: &[usize],
) -> Pipeline {
    let mut filters = HashMap::new();
    let extra_filters = conv_lengths.len();
    let mut pre_filter_names = Vec::with_capacity(PRE_FREQS.len() + extra_filters);
    let mut post_filter_names = Vec::with_capacity(POST_FREQS.len() + extra_filters);
    for (index, (&freq, &q)) in PRE_FREQS.iter().zip(PRE_QS.iter()).enumerate() {
        let name = format!("pre_bq_{}", index + 1);
        filters.insert(name.clone(), build_biquad_filter(freq, q));
        pre_filter_names.push(name);
    }
    for (index, (&freq, &q)) in POST_FREQS.iter().zip(POST_QS.iter()).enumerate() {
        let name = format!("post_bq_{}", index + 1);
        filters.insert(name.clone(), build_biquad_filter(freq, q));
        post_filter_names.push(name);
    }

    for (index, length) in conv_lengths.iter().enumerate() {
        let pre = format!("pre_conv_{}", index + 1);
        let post = format!("post_conv_{}", index + 1);
        filters.insert(pre.clone(), build_conv_filter(*length));
        filters.insert(post.clone(), build_conv_filter(*length));
        pre_filter_names.push(pre);
        post_filter_names.push(post);
    }

    let mixer = config::Mixer {
        description: None,
        channels: config::MixerChannels { r#in: 4, out: 2 },
        mapping: vec![
            config::MixerMapping {
                dest: 0,
                sources: vec![
                    config::MixerSource {
                        channel: 0,
                        gain: Some(0.0),
                        inverted: Some(false),
                        mute: Some(false),
                        scale: Some(config::GainScale::Decibel),
                    },
                    config::MixerSource {
                        channel: 2,
                        gain: Some(-6.0),
                        inverted: Some(false),
                        mute: Some(false),
                        scale: Some(config::GainScale::Decibel),
                    },
                ],
                mute: Some(false),
            },
            config::MixerMapping {
                dest: 1,
                sources: vec![
                    config::MixerSource {
                        channel: 1,
                        gain: Some(0.0),
                        inverted: Some(false),
                        mute: Some(false),
                        scale: Some(config::GainScale::Decibel),
                    },
                    config::MixerSource {
                        channel: 3,
                        gain: Some(-6.0),
                        inverted: Some(false),
                        mute: Some(false),
                        scale: Some(config::GainScale::Decibel),
                    },
                ],
                mute: Some(false),
            },
        ],
        labels: None,
    };

    let mut mixers = HashMap::new();
    mixers.insert("mix_4_to_2".to_string(), mixer);

    let conf = config::Configuration {
        title: None,
        description: None,
        devices: config::Devices {
            samplerate: 48000,
            chunksize,
            queuelimit: None,
            silence_threshold: None,
            silence_timeout_s: None,
            capture: config::CaptureDevice::Stdin(config::CaptureDeviceStdin {
                channels: 4,
                format: config::BinarySampleFormat::F32_LE,
                extra_samples: None,
                skip_bytes: None,
                read_bytes: None,
                labels: None,
            }),
            playback: config::PlaybackDevice::Stdout {
                channels: 2,
                format: config::BinarySampleFormat::F32_LE,
                wav_header: None,
            },
            enable_rate_adjust: None,
            target_level: None,
            adjust_interval_s: None,
            resampler: None,
            capture_samplerate: None,
            stop_on_rate_change: None,
            rate_measure_interval_s: None,
            volume_ramp_time_ms: None,
            volume_limit: None,
            multithreaded: Some(multithreaded),
            worker_threads: None,
        },
        mixers: Some(mixers),
        filters: Some(filters),
        processors: None,
        pipeline: Some(vec![
            config::PipelineStep::Filter(config::PipelineStepFilter {
                channels: None,
                names: pre_filter_names,
                description: None,
                bypassed: Some(false),
            }),
            config::PipelineStep::Mixer(config::PipelineStepMixer {
                name: "mix_4_to_2".to_string(),
                description: None,
                bypassed: Some(false),
            }),
            config::PipelineStep::Filter(config::PipelineStepFilter {
                channels: None,
                names: post_filter_names,
                description: None,
                bypassed: Some(false),
            }),
        ]),
    };

    let processing_params = Arc::new(ProcessingParameters::new(&[0.0_f32; 5], &[false; 5]));
    let filter_pool = camillalib::processing::build_processing_threadpool(
        multithreaded,
        conf.devices.worker_threads(),
        conf.devices.chunksize,
        conf.devices.samplerate,
    );
    Pipeline::from_config(conf, processing_params, filter_pool)
}

fn make_camilla_chunk(channels: usize, frames: usize, samplerate: usize) -> AudioChunk {
    let mut waveforms = Vec::with_capacity(channels);
    for _channel in 0..channels {
        let mut waveform = Vec::with_capacity(frames);
        for t in 0..frames {
            let val = (2.0 * std::f64::consts::PI * 1000.0 * (t as f64) / (samplerate as f64)).sin();
            waveform.push(val as CamillaFloat);
        }
        waveforms.push(waveform);
    }
    AudioChunk::new(
        waveforms,
        0.0 as CamillaFloat,
        0.0 as CamillaFloat,
        frames,
        frames,
    )
}

fn bench_filter<F: Filter + ?Sized>(filter: &mut F, chunk_size: usize, iters: usize) {
    let mut samples = vec![0.0f64; chunk_size];
    for _ in 0..100 {
        run_filter_slice(filter, &mut samples, chunk_size);
    }
    let start = std::time::Instant::now();
    for _ in 0..iters {
        run_filter_slice(filter, &mut samples, chunk_size);
    }
    let elapsed_ns = start.elapsed().as_nanos() as f64;
    let ns_per_frame = elapsed_ns / ((chunk_size * iters) as f64);
    println!("{ns_per_frame:.3}");
}

fn main() {
    let args: Vec<_> = std::env::args().collect();
    if args.len() < 2 {
        eprintln!("usage: {} <mode> ... — see source for mode args", args[0]);
        std::process::exit(2);
    }
    let bench_iters: usize = args
        .iter()
        .find_map(|a| a.strip_prefix("--bench="))
        .map(|n| n.parse().expect("--bench= expects an integer"))
        .unwrap_or(0);
    match args[1].as_str() {
        "bench" => {
            if args.len() < 3 {
                eprintln!("usage: {} bench <biquad|diffeq|conv|pipeline_biquad|pipeline_biquad_conv> [args...]", args[0]);
                std::process::exit(2);
            }
            let filter_type = &args[2];
            match filter_type.as_str() {
                "biquad" => {
                    let samplerate: usize = args.get(3).and_then(|s| s.parse().ok()).unwrap_or(44100);
                    let chunk_size: usize = args.get(4).and_then(|s| s.parse().ok()).unwrap_or(1024);
                    let iters: usize = args.get(5).and_then(|s| s.parse().ok()).unwrap_or(5000);
                    let coeffs = BiquadCoefficients::new(
                        -0.1462978543780541,
                        0.005350765548905586,
                        0.21476322779271284,
                        0.4295264555854257,
                        0.21476322779271284,
                    );
                    let mut filter = Biquad::new("test", samplerate, coeffs);
                    bench_filter(&mut filter, chunk_size, iters);
                }
                "diffeq" => {
                    let _samplerate: usize = args.get(3).and_then(|s| s.parse().ok()).unwrap_or(44100);
                    let chunk_size: usize = args.get(4).and_then(|s| s.parse().ok()).unwrap_or(1024);
                    let iters: usize = args.get(5).and_then(|s| s.parse().ok()).unwrap_or(5000);
                    let a = vec![1.0, -0.1462978543780541, 0.005350765548905586];
                    let b = vec![0.21476322779271284, 0.4295264555854257, 0.21476322779271284];
                    let mut filter = camillalib::filters::diffeq::DiffEq::new("test", a, b);
                    bench_filter(&mut filter, chunk_size, iters);
                }
                "conv" => {
                    let taps: usize = args.get(3).and_then(|s| s.parse().ok()).unwrap_or(1024);
                    let chunk_size: usize = args.get(4).and_then(|s| s.parse().ok()).unwrap_or(1024);
                    let iters: usize = args.get(5).and_then(|s| s.parse().ok()).unwrap_or(5000);
                    let coeffs = vec![0.0f64; taps];
                    let mut filter = FftConv::new("test", chunk_size, &coeffs);
                    bench_filter(&mut filter, chunk_size, iters);
                }
                "realfft" => {
                    let length: usize = args.get(3).and_then(|s| s.parse().ok()).unwrap_or(1024);
                    let iters: usize = args.get(4).and_then(|s| s.parse().ok()).unwrap_or(5000);
                    let mut planner = realfft::RealFftPlanner::<f64>::new();
                    let r2c = planner.plan_fft_forward(length);
                    let c2r = planner.plan_fft_inverse(length);
                    let mut in_real = r2c.make_input_vec();
                    let mut spec = r2c.make_output_vec();
                    let mut out_real = c2r.make_output_vec();
                    for i in 0..length {
                        in_real[i] = (2.0 * std::f64::consts::PI * 1000.0 * (i as f64) / 48000.0).sin();
                    }
                    // warm-up
                    for _ in 0..50 {
                        r2c.process(&mut in_real, &mut spec).unwrap();
                        c2r.process(&mut spec, &mut out_real).unwrap();
                    }
                    let start = std::time::Instant::now();
                    for _ in 0..iters {
                        r2c.process(&mut in_real, &mut spec).unwrap();
                        c2r.process(&mut spec, &mut out_real).unwrap();
                        std::hint::black_box(&out_real);
                    }
                    let elapsed_ns = start.elapsed().as_nanos() as f64;
                    let ns_per_roundtrip = elapsed_ns / (iters as f64);
                    println!("{ns_per_roundtrip:.3}");
                }
                "pipeline_biquad" => {
                    let multi = args.get(3).map(|s| s == "multi").unwrap_or(false);
                    let chunk_size: usize = args.get(4).and_then(|s| s.parse().ok()).unwrap_or(1024);
                    let iters: usize = args.get(5).and_then(|s| s.parse().ok()).unwrap_or(200);
                    let samplerate = 48000;

                    let mut pipeline = build_camilladsp_pipeline(chunk_size, multi, &[]);

                    for _ in 0..50 {
                        let chunk = make_camilla_chunk(4, chunk_size, samplerate);
                        let _out = pipeline.process_chunk(chunk);
                    }

                    let chunks: Vec<AudioChunk> = (0..iters)
                        .map(|_| make_camilla_chunk(4, chunk_size, samplerate))
                        .collect();

                    let start = std::time::Instant::now();
                    for chunk in chunks {
                        let out = pipeline.process_chunk(chunk);
                        std::hint::black_box(&out);
                    }
                    let elapsed_ms = (start.elapsed().as_nanos() as f64) / 1e6 / (iters as f64);
                    println!("{elapsed_ms:.3}");
                }
                "pipeline_biquad_conv" => {
                    let multi = args.get(3).map(|s| s == "multi").unwrap_or(false);
                    let chunk_size: usize = args.get(4).and_then(|s| s.parse().ok()).unwrap_or(1024);
                    let iters: usize = args.get(5).and_then(|s| s.parse().ok()).unwrap_or(10);
                    let conv_lengths = args
                        .get(6)
                        .and_then(|s| s.parse().ok())
                        .map(|taps| vec![taps, taps])
                        .unwrap_or_else(|| vec![32768, 65536]);
                    let samplerate = 48000;

                    let mut pipeline =
                        build_camilladsp_pipeline(chunk_size, multi, &conv_lengths);

                    for _ in 0..20 {
                        let chunk = make_camilla_chunk(4, chunk_size, samplerate);
                        let _out = pipeline.process_chunk(chunk);
                    }

                    let chunks: Vec<AudioChunk> = (0..iters)
                        .map(|_| make_camilla_chunk(4, chunk_size, samplerate))
                        .collect();

                    let start = std::time::Instant::now();
                    for chunk in chunks {
                        let out = pipeline.process_chunk(chunk);
                        std::hint::black_box(&out);
                    }
                    let elapsed_ms = (start.elapsed().as_nanos() as f64) / 1e6 / (iters as f64);
                    println!("{elapsed_ms:.3}");
                }
                other => {
                    eprintln!("unknown bench filter type: {other}");
                    std::process::exit(2);
                }
            }
            return;
        }
        "biquad" => {
            // <a1> <a2> <b0> <b1> <b2> <samplerate> <chunk_size> <input> <output>
            assert!(args.len() == 11, "biquad needs 9 trailing args");
            let a1: f64 = args[2].parse().unwrap();
            let a2: f64 = args[3].parse().unwrap();
            let b0: f64 = args[4].parse().unwrap();
            let b1: f64 = args[5].parse().unwrap();
            let b2: f64 = args[6].parse().unwrap();
            let samplerate: usize = args[7].parse().unwrap();
            let chunk_size: usize = args[8].parse().unwrap();
            let in_path = &args[9];
            let out_path = &args[10];
            let coeffs = BiquadCoefficients::new(a1, a2, b0, b1, b2);
            let mut filter = Biquad::new("test", samplerate, coeffs);
            let input = read_f64(in_path);
            let output = run_filter(&mut filter, input, chunk_size);
            write_f64(out_path, &output);
        }
        "gain" => {
            // <gain_db> <inverted:0|1> <mute:0|1> <chunk_size> <input> <output>
            assert!(args.len() == 8, "gain needs 6 trailing args");
            let gain_db: f64 = args[2].parse().unwrap();
            let inverted: bool = args[3] == "1";
            let mute: bool = args[4] == "1";
            let chunk_size: usize = args[5].parse().unwrap();
            let in_path = &args[6];
            let out_path = &args[7];
            let mut filter = Gain::new("test", gain_db, inverted, mute, false);
            let input = read_f64(in_path);
            let output = run_filter(&mut filter, input, chunk_size);
            write_f64(out_path, &output);
        }
        "volume" => {
            // <current_volume_db> <mute:0|1> <samplerate> <chunk_size> <input> <output>
            // ramp_time_ms is forced to 0 so the filter takes the constant-gain
            // branch on every chunk — this lets the Swift comparison test
            // ignore ramp state.
            assert!(args.len() == 8, "volume needs 6 trailing args");
            let current_volume: f32 = args[2].parse().unwrap();
            let mute: bool = args[3] == "1";
            let samplerate: usize = args[4].parse().unwrap();
            let chunk_size: usize = args[5].parse().unwrap();
            let in_path = &args[6];
            let out_path = &args[7];
            let processing_params = Arc::new(ProcessingParameters::new(
                &[current_volume, 0.0, 0.0, 0.0, 0.0],
                &[mute, false, false, false, false],
            ));
            let mut filter = Volume::new(
                "test",
                /*ramp_time_ms=*/ 0.0,
                /*limit=*/ 50.0,
                current_volume,
                mute,
                chunk_size,
                samplerate,
                processing_params,
                /*fader=*/ 0,
            );
            let input = read_f64(in_path);
            let output = run_filter(&mut filter, input, chunk_size);
            write_f64(out_path, &output);
        }
        "loudness" => {
            // <current_volume_db> <reference_level_db> <high_boost_db>
            //   <low_boost_db> <attenuate_mid:0|1> <samplerate> <chunk_size>
            //   <input> <output>
            assert!(args.len() == 11, "loudness needs 9 trailing args");
            let current_volume: f32 = args[2].parse().unwrap();
            let reference_level: f32 = args[3].parse().unwrap();
            let high_boost: f32 = args[4].parse().unwrap();
            let low_boost: f32 = args[5].parse().unwrap();
            let attenuate_mid: bool = args[6] == "1";
            let samplerate: usize = args[7].parse().unwrap();
            let chunk_size: usize = args[8].parse().unwrap();
            let in_path = &args[9];
            let out_path = &args[10];
            let processing_params = Arc::new(ProcessingParameters::new(
                &[current_volume, 0.0, 0.0, 0.0, 0.0],
                &[false, false, false, false, false],
            ));
            // Make sure current_volume on the shared params reflects what we
            // pass in — Loudness::process_waveform reads
            // processing_params.current_volume(fader), not target.
            processing_params.set_current_volume(0, current_volume);
            let conf = LoudnessParameters {
                reference_level,
                high_boost: Some(high_boost),
                low_boost: Some(low_boost),
                high_freq: None,
                low_freq: None,
                high_q: None,
                low_q: None,
                fader: Some(LoudnessFader::Main),
                attenuate_mid: Some(attenuate_mid),
            };
            let mut filter = Loudness::from_config("test", conf, samplerate, processing_params);
            let input = read_f64(in_path);
            let output = run_filter(&mut filter, input, chunk_size);
            write_f64(out_path, &output);
        }
        "conv" => {
            // <chunk_size> <coeffs_path> <input> <output> [--bench=N]
            assert!(args.len() >= 6, "conv needs at least 4 trailing args");
            let chunk_size: usize = args[2].parse().unwrap();
            let coeffs_path = &args[3];
            let in_path = &args[4];
            let out_path = &args[5];
            let coeffs = read_f64(coeffs_path);
            let mut filter = FftConv::new("test", chunk_size, &coeffs);
            let input = read_f64(in_path);
            if bench_iters == 0 {
                let output = run_filter(&mut filter, input, chunk_size);
                write_f64(out_path, &output);
            } else {
                let mut samples = input.clone();
                run_filter_slice(&mut filter, &mut samples, chunk_size);
                let start = std::time::Instant::now();
                for _ in 0..bench_iters {
                    samples.copy_from_slice(&input);
                    run_filter_slice(&mut filter, &mut samples, chunk_size);
                }
                let elapsed_ns = start.elapsed().as_nanos();
                let frames_per_iter = samples.len();
                eprintln!(
                    "BENCH_NS_TOTAL={elapsed_ns}  BENCH_OUT_FRAMES_PER_ITER={frames_per_iter}  BENCH_ITERS={bench_iters}  BENCH_MODE=conv"
                );
            }
        }
        "delay" => {
            // delay <delay_value> <unit:ms|us|samples|mm> <subsample:0|1> <samplerate> <chunk_size> <input> <output>
            assert!(args.len() == 9, "delay needs 7 trailing args");
            let delay_val: f64 = args[2].parse().unwrap();
            let unit_str = &args[3];
            let subsample: bool = args[4] == "1";
            let samplerate: usize = args[5].parse().unwrap();
            let chunk_size: usize = args[6].parse().unwrap();
            let in_path = &args[7];
            let out_path = &args[8];
            let unit = match unit_str.as_str() {
                "ms" => camillalib::config::DelayUnit::Milliseconds,
                "us" => camillalib::config::DelayUnit::Microseconds,
                "s" => camillalib::config::DelayUnit::Seconds,
                "samples" => camillalib::config::DelayUnit::Samples,
                "mm" => camillalib::config::DelayUnit::Millimetres,
                _ => panic!("invalid unit"),
            };
            let conf = camillalib::config::DelayParameters {
                delay: delay_val,
                delay_unit: unit,
                subsample: Some(subsample),
            };
            let mut filter =
                camillalib::filters::basicfilters::Delay::from_config("test", samplerate, conf);
            let input = read_f64(in_path);
            let output = run_filter(&mut filter, input, chunk_size);
            write_f64(out_path, &output);
        }
        "biquad_combo" => {
            let combo_type = &args[2];
            let conf = match combo_type.as_str() {
                "butterworth_lowpass" => {
                    let freq: f64 = args[3].parse().unwrap();
                    let order: usize = args[4].parse().unwrap();
                    camillalib::config::BiquadComboParameters::ButterworthLowpass { freq, order }
                }
                "butterworth_highpass" => {
                    let freq: f64 = args[3].parse().unwrap();
                    let order: usize = args[4].parse().unwrap();
                    camillalib::config::BiquadComboParameters::ButterworthHighpass { freq, order }
                }
                "linkwitz_riley_lowpass" => {
                    let freq: f64 = args[3].parse().unwrap();
                    let order: usize = args[4].parse().unwrap();
                    camillalib::config::BiquadComboParameters::LinkwitzRileyLowpass { freq, order }
                }
                "linkwitz_riley_highpass" => {
                    let freq: f64 = args[3].parse().unwrap();
                    let order: usize = args[4].parse().unwrap();
                    camillalib::config::BiquadComboParameters::LinkwitzRileyHighpass { freq, order }
                }
                "tilt" => {
                    let gain: f64 = args[3].parse().unwrap();
                    camillalib::config::BiquadComboParameters::Tilt { gain }
                }
                "n_point_peq" => {
                    let bands_str = &args[3];
                    let bands: Vec<camillalib::config::PeqBand> = bands_str
                        .split(',')
                        .map(|b| {
                            let parts: Vec<&str> = b.split(':').collect();
                            assert_eq!(parts.len(), 3, "each band must be freq:q:gain");
                            camillalib::config::PeqBand {
                                freq: parts[0].parse().unwrap(),
                                q: parts[1].parse().unwrap(),
                                gain: parts[2].parse().unwrap(),
                            }
                        })
                        .collect();
                    camillalib::config::BiquadComboParameters::NPointPeq { bands }
                }
                "graphic_equalizer" => {
                    let freq_min: f32 = args[3].parse().unwrap();
                    let freq_max: f32 = args[4].parse().unwrap();
                    let gains: Vec<f32> = args[5].split(',').map(|s| s.parse().unwrap()).collect();
                    let params_json = format!(
                        r#"{{"freq_min":{},"freq_max":{},"gains":{:?}}}"#,
                        freq_min, freq_max, gains
                    );
                    let ge_params = serde_json::from_str(&params_json).unwrap();
                    camillalib::config::BiquadComboParameters::GraphicEqualizer(ge_params)
                }
                _ => panic!("unknown combo type"),
            };
            let last_args_start = args.len() - 4;
            let samplerate: usize = args[last_args_start].parse().unwrap();
            let chunk_size: usize = args[last_args_start + 1].parse().unwrap();
            let in_path = &args[last_args_start + 2];
            let out_path = &args[last_args_start + 3];
            let stages = camillalib::filters::biquadcombo::stages(samplerate, conf);
            let mut filter = camillalib::filters::biquadcombo::Combo::new(
                "test", samplerate, stages,
            );
            let input = read_f64(in_path);
            let output = run_filter(&mut filter, input, chunk_size);
            write_f64(out_path, &output);
        }
        "diff_eq" => {
            let a: Vec<f64> = args[2].split(',').map(|s| s.parse().unwrap()).collect();
            let b: Vec<f64> = args[3].split(',').map(|s| s.parse().unwrap()).collect();
            let chunk_size: usize = args[4].parse().unwrap();
            let in_path = &args[5];
            let out_path = &args[6];
            let mut filter = camillalib::filters::diffeq::DiffEq::new("test", a, b);
            let input = read_f64(in_path);
            let output = run_filter(&mut filter, input, chunk_size);
            write_f64(out_path, &output);
        }
        "dither" => {
            let dither_type_str = &args[2];
            let bits: usize = args[3].parse().unwrap();
            let mut amp = None;
            let last_args_start = if dither_type_str == "flat" {
                amp = Some(args[4].parse().unwrap());
                5
            } else {
                4
            };
            let chunk_size: usize = args[last_args_start].parse().unwrap();
            let in_path = &args[last_args_start + 1];
            let out_path = &args[last_args_start + 2];
            let conf = match dither_type_str.as_str() {
                "none" => camillalib::config::DitherParameters::None { bits },
                "flat" => camillalib::config::DitherParameters::Flat {
                    bits,
                    amplitude: amp.unwrap_or(2.0),
                },
                "highpass" => camillalib::config::DitherParameters::Highpass { bits },
                "lipshitz441" => camillalib::config::DitherParameters::Lipshitz441 { bits },
                _ => panic!("unsupported dither type in harness"),
            };
            let mut filter = camillalib::filters::dither::Dither::from_config("test", conf);
            let input = read_f64(in_path);
            let output = run_filter(&mut filter, input, chunk_size);
            write_f64(out_path, &output);
        }
        "clipper" => {
            let clip_limit: f64 = args[2].parse().unwrap();
            let soft_clip: bool = args[3] == "1";
            let chunk_size: usize = args[4].parse().unwrap();
            let in_path = &args[5];
            let out_path = &args[6];
            let conf = camillalib::config::ClipperParameters {
                clip_limit,
                soft_clip: Some(soft_clip),
            };
            let mut filter = camillalib::filters::clipper::Clipper::from_config("test", conf);
            let input = read_f64(in_path);
            let output = run_filter(&mut filter, input, chunk_size);
            write_f64(out_path, &output);
        }
        "lookahead_limiter" => {
            let limit: f64 = args[2].parse().unwrap();
            let attack: f64 = args[3].parse().unwrap();
            let release: f64 = args[4].parse().unwrap();
            let unit_str = &args[5];
            let samplerate: usize = args[6].parse().unwrap();
            let chunk_size: usize = args[7].parse().unwrap();
            let in_path = &args[8];
            let out_path = &args[9];
            let unit = match unit_str.as_str() {
                "ms" => camillalib::config::TimeUnit::Milliseconds,
                "us" => camillalib::config::TimeUnit::Microseconds,
                "s" => camillalib::config::TimeUnit::Seconds,
                "samples" => camillalib::config::TimeUnit::Samples,
                _ => panic!("invalid unit"),
            };
            let conf = camillalib::config::LookaheadLimiterParameters {
                limit,
                attack,
                attack_unit: unit,
                release,
                release_unit: unit,
            };
            let mut filter = camillalib::filters::lookahead_limiter::LookaheadLimiter::from_config(
                "test", conf, samplerate, chunk_size,
            );
            let input = read_f64(in_path);
            let output = run_filter(&mut filter, input, chunk_size);
            write_f64(out_path, &output);
        }
        "compressor" => {
            assert!(args.len() == 13, "compressor needs 11 trailing args");
            let attack: f64 = args[2].parse().unwrap();
            let release: f64 = args[3].parse().unwrap();
            let threshold: f64 = args[4].parse().unwrap();
            let factor: f64 = args[5].parse().unwrap();
            let makeup_gain: f64 = args[6].parse().unwrap();
            let soft_clip: bool = args[7] == "1";
            let clip_limit = if args[8] == "none" {
                None
            } else {
                Some(args[8].parse().unwrap())
            };
            let samplerate: usize = args[9].parse().unwrap();
            let chunk_size: usize = args[10].parse().unwrap();
            let in_path = &args[11];
            let out_path = &args[12];

            let params = camillalib::config::CompressorParameters {
                channels: 1,
                monitor_channels: None,
                process_channels: None,
                attack,
                attack_unit: camillalib::config::TimeUnit::Seconds,
                release,
                release_unit: camillalib::config::TimeUnit::Seconds,
                threshold,
                factor,
                makeup_gain: Some(makeup_gain),
                soft_clip: Some(soft_clip),
                clip_limit,
            };
            let mut processor = Compressor::from_config("test", params, samplerate, chunk_size);
            let input = read_f64(in_path);

            let mut output = Vec::with_capacity(input.len());
            for chunk in input.chunks(chunk_size) {
                let waveforms = vec![chunk.to_vec()];
                let mut audio_chunk =
                    AudioChunk::new(waveforms, 1.0, -1.0, chunk.len(), chunk.len());
                processor
                    .process_chunk(&mut audio_chunk);
                output.extend_from_slice(&audio_chunk.waveforms[0]);
            }
            write_f64(out_path, &output);
        }
        "noisegate" => {
            assert!(args.len() == 10, "noisegate needs 8 trailing args");
            let attack: f64 = args[2].parse().unwrap();
            let release: f64 = args[3].parse().unwrap();
            let threshold: f64 = args[4].parse().unwrap();
            let attenuation: f64 = args[5].parse().unwrap();
            let samplerate: usize = args[6].parse().unwrap();
            let chunk_size: usize = args[7].parse().unwrap();
            let in_path = &args[8];
            let out_path = &args[9];

            let params = camillalib::config::NoiseGateParameters {
                channels: 1,
                monitor_channels: None,
                process_channels: None,
                attack,
                attack_unit: camillalib::config::TimeUnit::Seconds,
                release,
                release_unit: camillalib::config::TimeUnit::Seconds,
                threshold,
                attenuation,
            };
            let mut processor = NoiseGate::from_config("test", params, samplerate, chunk_size);
            let input = read_f64(in_path);

            let mut output = Vec::with_capacity(input.len());
            for chunk in input.chunks(chunk_size) {
                let waveforms = vec![chunk.to_vec()];
                let mut audio_chunk =
                    AudioChunk::new(waveforms, 1.0, -1.0, chunk.len(), chunk.len());
                processor
                    .process_chunk(&mut audio_chunk);
                output.extend_from_slice(&audio_chunk.waveforms[0]);
            }
            write_f64(out_path, &output);
        }
        "race" => {
            assert!(args.len() == 14, "race needs 12 trailing args");
            let channel_a: usize = args[2].parse().unwrap();
            let channel_b: usize = args[3].parse().unwrap();
            let delay: f64 = args[4].parse().unwrap();
            let unit_str = &args[5];
            let subsample_delay: bool = args[6] == "1";
            let attenuation: f64 = args[7].parse().unwrap();
            let samplerate: usize = args[8].parse().unwrap();
            let chunk_size: usize = args[9].parse().unwrap();
            let in_ch0 = &args[10];
            let in_ch1 = &args[11];
            let out_ch0 = &args[12];
            let out_ch1 = &args[13];

            let delay_unit = match unit_str.as_str() {
                "ms" => camillalib::config::DelayUnit::Milliseconds,
                "us" => camillalib::config::DelayUnit::Microseconds,
                "s" => camillalib::config::DelayUnit::Seconds,
                "samples" => camillalib::config::DelayUnit::Samples,
                "mm" => camillalib::config::DelayUnit::Millimetres,
                _ => panic!("invalid unit"),
            };

            let params = camillalib::config::RACEParameters {
                channels: 2,
                channel_a,
                channel_b,
                delay,
                subsample_delay: Some(subsample_delay),
                delay_unit,
                attenuation,
            };
            let mut processor = RACE::from_config("test", params, samplerate);
            let input0 = read_f64(in_ch0);
            let input1 = read_f64(in_ch1);
            assert!(
                input0.len() == input1.len(),
                "input channel lengths must match"
            );

            let mut output0 = Vec::with_capacity(input0.len());
            let mut output1 = Vec::with_capacity(input1.len());

            for (chunk0, chunk1) in input0.chunks(chunk_size).zip(input1.chunks(chunk_size)) {
                let waveforms = vec![chunk0.to_vec(), chunk1.to_vec()];
                let mut audio_chunk =
                    AudioChunk::new(waveforms, 1.0, -1.0, chunk0.len(), chunk0.len());
                processor
                    .process_chunk(&mut audio_chunk);
                output0.extend_from_slice(&audio_chunk.waveforms[0]);
                output1.extend_from_slice(&audio_chunk.waveforms[1]);
            }
            write_f64(out_ch0, &output0);
            write_f64(out_ch1, &output1);
        }
        "lookahead_limiter_proc" => {
            assert!(args.len() == 16, "lookahead_limiter_proc needs 14 trailing args");
            let channels: usize = args[2].parse().unwrap();
            let monitor_str = &args[3];
            let process_str = &args[4];
            let limit: f64 = args[5].parse().unwrap();
            let attack: f64 = args[6].parse().unwrap();
            let release: f64 = args[7].parse().unwrap();
            let unit_str = &args[8];
            let delay_processed_only: bool = args[9] == "1";
            let samplerate: usize = args[10].parse().unwrap();
            let chunk_size: usize = args[11].parse().unwrap();
            let in_ch0 = &args[12];
            let in_ch1 = &args[13];
            let out_ch0 = &args[14];
            let out_ch1 = &args[15];

            let monitor_channels = if monitor_str == "none" {
                None
            } else {
                Some(monitor_str.split(',').map(|s| s.parse().unwrap()).collect())
            };

            let process_channels = if process_str == "none" {
                None
            } else {
                Some(process_str.split(',').map(|s| s.parse().unwrap()).collect())
            };

            let unit = match unit_str.as_str() {
                "ms" => camillalib::config::TimeUnit::Milliseconds,
                "us" => camillalib::config::TimeUnit::Microseconds,
                "s" => camillalib::config::TimeUnit::Seconds,
                "samples" => camillalib::config::TimeUnit::Samples,
                _ => panic!("invalid unit"),
            };

            let params = camillalib::config::LookaheadLimiterProcessorParameters {
                channels,
                monitor_channels,
                process_channels,
                limit,
                attack,
                attack_unit: unit,
                release,
                release_unit: unit,
                delay_processed_only: Some(delay_processed_only),
            };

            let mut processor = camillalib::processors::lookahead_limiter::LookaheadLimiter::from_config(
                "test", params, samplerate, chunk_size,
            );

            let input0 = read_f64(in_ch0);
            let input1 = read_f64(in_ch1);
            assert!(
                input0.len() == input1.len(),
                "input channel lengths must match"
            );

            let mut output0 = Vec::with_capacity(input0.len());
            let mut output1 = Vec::with_capacity(input1.len());

            for (chunk0, chunk1) in input0.chunks(chunk_size).zip(input1.chunks(chunk_size)) {
                let waveforms = vec![chunk0.to_vec(), chunk1.to_vec()];
                let mut audio_chunk =
                    AudioChunk::new(waveforms, 1.0, -1.0, chunk0.len(), chunk0.len());
                processor
                    .process_chunk(&mut audio_chunk);
                output0.extend_from_slice(&audio_chunk.waveforms[0]);
                output1.extend_from_slice(&audio_chunk.waveforms[1]);
            }
            write_f64(out_ch0, &output0);
            write_f64(out_ch1, &output1);
        }
        "filter_json" => {
            // filter_json <filter_json> <samplerate> <chunk_size> <input> <output>
            // Runs a Biquad or Conv filter given as config JSON, so the
            // coefficient design and the IR file readers are compared too.
            assert!(args.len() == 7, "filter_json needs 5 trailing args");
            let conf: config::Filter = serde_json::from_str(&args[2]).expect("filter json");
            let samplerate: usize = args[3].parse().unwrap();
            let chunk_size: usize = args[4].parse().unwrap();
            let input = read_f64(&args[5]);
            let output = match conf {
                config::Filter::Biquad { parameters, .. } => {
                    let coeffs = BiquadCoefficients::from_config(samplerate, parameters);
                    let mut filter = Biquad::new("test", samplerate, coeffs);
                    run_filter(&mut filter, input, chunk_size)
                }
                config::Filter::Conv { parameters, .. } => {
                    let mut filter = FftConv::from_config("test", chunk_size, parameters);
                    run_filter(&mut filter, input, chunk_size)
                }
                _ => panic!("filter_json supports Biquad and Conv"),
            };
            write_f64(&args[6], &output);
        }
        other => {
            eprintln!("unknown mode: {other}");
            std::process::exit(2);
        }
    }
}
