use std::io::Cursor;

const MAX_IMAGE_BYTES: usize = 20 * 1024 * 1024;
const MAX_IMAGE_DIM: u32 = 8192;

#[derive(Debug, Clone)]
pub struct GrayImage {
    pub width: usize,
    pub height: usize,
    pub luma: Vec<u8>,
}

/// Composite a grayscale sample with alpha onto a white (255) background so
/// transparent QR PNG screenshots stay high-contrast and scannable.
#[inline]
fn blend_on_white(luma: u8, alpha: u8) -> u8 {
    if alpha == 255 {
        luma
    } else if alpha == 0 {
        255
    } else {
        let a = alpha as u16;
        ((luma as u16 * a + 255 * (255 - a) + 127) / 255) as u8
    }
}

#[inline]
fn rgb_to_luma(r: u8, g: u8, b: u8) -> u8 {
    ((r as u32 * 77 + g as u32 * 150 + b as u32 * 29) >> 8) as u8
}

/// Decode a QR code from raw PNG or JPEG file bytes (pure Rust, zero C deps).
pub fn decode_qr_from_image_bytes(bytes: &[u8]) -> Result<String, String> {
    if bytes.is_empty() {
        return Err("图片数据为空".to_string());
    }
    if bytes.len() > MAX_IMAGE_BYTES {
        return Err("图片文件过大（上限 20 MB）".to_string());
    }
    let gray = decode_image_to_gray(bytes)?;
    decode_qr_from_gray(&gray)
}

/// Decode a QR code from raw RGBA8888 pixels (width * height * 4 bytes).
/// Used as an universal format fallback when ArkTS ImageKit decodes WebP/HEIC/etc.
pub fn decode_qr_from_rgba(rgba: &[u8], width: u32, height: u32) -> Result<String, String> {
    if width == 0 || height == 0 || width > MAX_IMAGE_DIM || height > MAX_IMAGE_DIM {
        return Err("图片尺寸无效".to_string());
    }
    let expected = (width as usize)
        .checked_mul(height as usize)
        .and_then(|n| n.checked_mul(4))
        .ok_or_else(|| "图片尺寸溢出".to_string())?;
    if rgba.len() < expected {
        return Err("像素缓冲区长度不足".to_string());
    }
    let pixels = (width as usize) * (height as usize);
    let mut luma = Vec::with_capacity(pixels);
    for px in rgba[..expected].chunks_exact(4) {
        let l = rgb_to_luma(px[0], px[1], px[2]);
        luma.push(blend_on_white(l, px[3]));
    }
    let gray = GrayImage {
        width: width as usize,
        height: height as usize,
        luma,
    };
    decode_qr_from_gray(&gray)
}

fn decode_image_to_gray(bytes: &[u8]) -> Result<GrayImage, String> {
    if bytes.len() >= 8 && &bytes[..8] == b"\x89PNG\r\n\x1a\n" {
        decode_png_to_gray(bytes)
    } else if bytes.len() >= 3 && bytes[0] == 0xFF && bytes[1] == 0xD8 && bytes[2] == 0xFF {
        decode_jpeg_to_gray(bytes)
    } else {
        Err("暂不支持的图片格式，请使用 PNG 或 JPEG".to_string())
    }
}

fn decode_png_to_gray(bytes: &[u8]) -> Result<GrayImage, String> {
    let mut decoder = png::Decoder::new(Cursor::new(bytes));
    decoder.set_transformations(png::Transformations::EXPAND | png::Transformations::STRIP_16);
    let mut reader = decoder
        .read_info()
        .map_err(|e| format!("PNG 解析失败: {}", e))?;
    let info = reader.info();
    if info.width == 0 || info.height == 0 || info.width > MAX_IMAGE_DIM || info.height > MAX_IMAGE_DIM {
        return Err("PNG 图片尺寸超出限制".to_string());
    }
    let buf_size = reader
        .output_buffer_size()
        .ok_or_else(|| "PNG 缓冲区大小无效".to_string())?;
    if buf_size > 128 * 1024 * 1024 {
        return Err("PNG 解码后内存过大".to_string());
    }
    let mut buf = vec![0u8; buf_size];
    let out_info = reader
        .next_frame(&mut buf)
        .map_err(|e| format!("PNG 解码失败: {}", e))?;
    let frame = &buf[..out_info.buffer_size()];
    let w = out_info.width as usize;
    let h = out_info.height as usize;
    let pixels = w * h;

    let mut luma = Vec::with_capacity(pixels);
    match out_info.color_type {
        png::ColorType::Grayscale => {
            luma.extend_from_slice(&frame[..pixels.min(frame.len())]);
        }
        png::ColorType::GrayscaleAlpha => {
            for px in frame.chunks_exact(2).take(pixels) {
                luma.push(blend_on_white(px[0], px[1]));
            }
        }
        png::ColorType::Rgb => {
            for px in frame.chunks_exact(3).take(pixels) {
                luma.push(rgb_to_luma(px[0], px[1], px[2]));
            }
        }
        png::ColorType::Rgba => {
            for px in frame.chunks_exact(4).take(pixels) {
                luma.push(blend_on_white(rgb_to_luma(px[0], px[1], px[2]), px[3]));
            }
        }
        _ => return Err("不支持的 PNG 像素格式".to_string()),
    }
    if luma.len() != pixels {
        return Err("PNG 像素数据不完整".to_string());
    }
    Ok(GrayImage {
        width: w,
        height: h,
        luma,
    })
}

fn decode_jpeg_to_gray(bytes: &[u8]) -> Result<GrayImage, String> {
    let mut decoder = zune_jpeg::JpegDecoder::new(Cursor::new(bytes));
    decoder
        .decode_headers()
        .map_err(|e| format!("JPEG 头部解析失败: {}", e))?;
    let (w, h) = decoder
        .dimensions()
        .ok_or_else(|| "JPEG 缺少尺寸信息".to_string())?;
    if w == 0 || h == 0 || w > MAX_IMAGE_DIM as usize || h > MAX_IMAGE_DIM as usize {
        return Err("JPEG 图片尺寸超出限制".to_string());
    }
    let decoded = decoder
        .decode()
        .map_err(|e| format!("JPEG 解码失败: {}", e))?;
    let pixels = w * h;
    let colorspace = decoder.output_colorspace();
    let mut luma = Vec::with_capacity(pixels);
    match colorspace {
        Some(zune_jpeg::zune_core::colorspace::ColorSpace::Luma) => {
            luma.extend_from_slice(&decoded[..pixels.min(decoded.len())]);
        }
        Some(zune_jpeg::zune_core::colorspace::ColorSpace::RGB) => {
            for px in decoded.chunks_exact(3).take(pixels) {
                luma.push(rgb_to_luma(px[0], px[1], px[2]));
            }
        }
        Some(zune_jpeg::zune_core::colorspace::ColorSpace::RGBA) => {
            for px in decoded.chunks_exact(4).take(pixels) {
                luma.push(blend_on_white(rgb_to_luma(px[0], px[1], px[2]), px[3]));
            }
        }
        _ => {
            if decoded.len() == pixels * 3 {
                for px in decoded.chunks_exact(3).take(pixels) {
                    luma.push(rgb_to_luma(px[0], px[1], px[2]));
                }
            } else if decoded.len() == pixels {
                luma.extend_from_slice(&decoded);
            } else {
                return Err("不支持的 JPEG 色彩空间".to_string());
            }
        }
    }
    if luma.len() != pixels {
        return Err("JPEG 像素数据不完整".to_string());
    }
    Ok(GrayImage {
        width: w,
        height: h,
        luma,
    })
}

fn try_rqrr(gray: &GrayImage) -> Option<String> {
    let mut img = rqrr::PreparedImage::prepare_from_greyscale(
        gray.width,
        gray.height,
        |x, y| gray.luma[y * gray.width + x],
    );
    for grid in img.detect_grids() {
        if let Ok((_meta, content)) = grid.decode() {
            let trimmed = content.trim();
            if !trimmed.is_empty() {
                return Some(content);
            }
        }
    }
    None
}

fn pad_white(gray: &GrayImage, pad: usize) -> GrayImage {
    let nw = gray.width + pad * 2;
    let nh = gray.height + pad * 2;
    let mut luma = vec![255u8; nw * nh];
    for y in 0..gray.height {
        let src_start = y * gray.width;
        let dst_start = (y + pad) * nw + pad;
        luma[dst_start..dst_start + gray.width].copy_from_slice(&gray.luma[src_start..src_start + gray.width]);
    }
    GrayImage {
        width: nw,
        height: nh,
        luma,
    }
}

fn downscale_box(gray: &GrayImage, factor: usize) -> GrayImage {
    let nw = (gray.width / factor).max(1);
    let nh = (gray.height / factor).max(1);
    let mut luma = Vec::with_capacity(nw * nh);
    let area = (factor * factor) as u32;
    for y in 0..nh {
        for x in 0..nw {
            let mut sum = 0u32;
            for dy in 0..factor {
                let sy = (y * factor + dy).min(gray.height - 1);
                for dx in 0..factor {
                    let sx = (x * factor + dx).min(gray.width - 1);
                    sum += gray.luma[sy * gray.width + sx] as u32;
                }
            }
            luma.push((sum / area) as u8);
        }
    }
    GrayImage {
        width: nw,
        height: nh,
        luma,
    }
}

fn invert_gray(gray: &GrayImage) -> GrayImage {
    GrayImage {
        width: gray.width,
        height: gray.height,
        luma: gray.luma.iter().map(|&v| 255 - v).collect(),
    }
}

/// Multi-pass QR decoder handling standard screenshots, tightly cropped QRs,
/// high-resolution anti-aliased screenshots, and dark-mode inverted QR codes.
pub fn decode_qr_from_gray(gray: &GrayImage) -> Result<String, String> {
    if gray.width < 16 || gray.height < 16 {
        return Err("图片分辨率过低，无法识别二维码".to_string());
    }

    // Pass 1: native resolution
    if let Some(s) = try_rqrr(gray) {
        return Ok(s);
    }

    // Pass 2: add white quiet zone (helps tightly cropped QR screenshots)
    let pad = (gray.width.min(gray.height) / 10).clamp(16, 64);
    let padded = pad_white(gray, pad);
    if let Some(s) = try_rqrr(&padded) {
        return Ok(s);
    }

    // Pass 3: box downscale for high-resolution phone screenshots (suppresses moire/aliasing)
    let max_dim = gray.width.max(gray.height);
    if max_dim > 900 {
        let factor = if max_dim > 2200 { 3 } else { 2 };
        let small = downscale_box(gray, factor);
        if let Some(s) = try_rqrr(&small) {
            return Ok(s);
        }
        let small_padded = pad_white(&small, 20);
        if let Some(s) = try_rqrr(&small_padded) {
            return Ok(s);
        }
    }

    // Pass 4: inverted luma (dark-mode QR codes: white modules on dark background)
    let inv = invert_gray(gray);
    if let Some(s) = try_rqrr(&inv) {
        return Ok(s);
    }
    let inv_padded = pad_white(&inv, pad);
    if let Some(s) = try_rqrr(&inv_padded) {
        return Ok(s);
    }

    Err("未在图片中识别到有效二维码".to_string())
}

/// Encode text into a crisp black-on-white RGB PNG QR code (pure Rust, zero C deps).
/// Uses EcLevel::M for reliable scanning while keeping WireGuard configs compact.
pub fn encode_qr_png(content: &str, module_px: u32, quiet: u32) -> Result<Vec<u8>, String> {
    if content.trim().is_empty() {
        return Err("二维码内容为空".to_string());
    }
    if content.len() > 2900 {
        return Err("配置内容过长，无法生成二维码".to_string());
    }
    let scale = module_px.clamp(4, 16) as usize;
    let pad = quiet.clamp(2, 8) as usize;
    let code = qrcode::QrCode::with_error_correction_level(content.as_bytes(), qrcode::EcLevel::M)
        .map_err(|e| format!("生成二维码失败: {}", e))?;
    let modules = code.width();
    let total = modules + pad * 2;
    let w = total * scale;
    let h = total * scale;

    let mut raw = vec![255u8; w * h * 3];
    for my in 0..modules {
        for mx in 0..modules {
            if code[(mx, my)] == qrcode::Color::Dark {
                let y0 = (my + pad) * scale;
                let x0 = (mx + pad) * scale;
                for dy in 0..scale {
                    let row_off = (y0 + dy) * w * 3;
                    for dx in 0..scale {
                        let i = row_off + (x0 + dx) * 3;
                        raw[i] = 18;
                        raw[i + 1] = 21;
                        raw[i + 2] = 26;
                    }
                }
            }
        }
    }

    let mut out = Vec::new();
    {
        let mut enc = png::Encoder::new(&mut out, w as u32, h as u32);
        enc.set_color(png::ColorType::Rgb);
        enc.set_depth(png::BitDepth::Eight);
        let mut writer = enc
            .write_header()
            .map_err(|e| format!("PNG 编码失败: {}", e))?;
        writer
            .write_image_data(&raw)
            .map_err(|e| format!("PNG 写入失败: {}", e))?;
    }
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::config::{generate_keypair, parse_config};
    use qrcode::QrCode;

    fn make_synthetic_wg_conf() -> String {
        let c = generate_keypair();
        let p = generate_keypair();
        format!(
            "[Interface]\nPrivateKey = {}\nAddress = 10.20.30.2/24\nDNS = 1.1.1.1\n\n[Peer]\nPublicKey = {}\nAllowedIPs = 192.168.0.0/16\nEndpoint = 203.0.113.10:51820\n",
            c.private_key, p.public_key
        )
    }

    fn encode_qr_png(content: &str, scale: usize, quiet: usize, invert: bool, transparent_bg: bool) -> Vec<u8> {
        let code = QrCode::new(content.as_bytes()).unwrap();
        let modules = code.width();
        let total = modules + quiet * 2;
        let w = total * scale;
        let h = total * scale;

        let mut raw = Vec::with_capacity(w * h * if transparent_bg { 4 } else { 3 });
        for y in 0..h {
            let my = y / scale;
            for x in 0..w {
                let mx = x / scale;
                let dark = mx >= quiet
                    && mx < quiet + modules
                    && my >= quiet
                    && my < quiet + modules
                    && code[(mx - quiet, my - quiet)] == qrcode::Color::Dark;
                let is_dark_px = if invert { !dark } else { dark };
                if transparent_bg {
                    if is_dark_px {
                        raw.extend_from_slice(&[0, 0, 0, 255]);
                    } else {
                        raw.extend_from_slice(&[0, 0, 0, 0]);
                    }
                } else {
                    let v = if is_dark_px { 0u8 } else { 255u8 };
                    raw.extend_from_slice(&[v, v, v]);
                }
            }
        }

        let mut out = Vec::new();
        {
            let mut enc = png::Encoder::new(&mut out, w as u32, h as u32);
            enc.set_color(if transparent_bg {
                png::ColorType::Rgba
            } else {
                png::ColorType::Rgb
            });
            enc.set_depth(png::BitDepth::Eight);
            let mut writer = enc.write_header().unwrap();
            writer.write_image_data(&raw).unwrap();
        }
        out
    }

    #[test]
    fn decode_synthetic_wg_qr_png_standard() {
        let conf = make_synthetic_wg_conf();
        let png_bytes = encode_qr_png(&conf, 6, 4, false, false);
        let decoded = decode_qr_from_image_bytes(&png_bytes).unwrap();
        assert_eq!(decoded, conf);
        let parsed = parse_config(&decoded).unwrap();
        assert_eq!(parsed.peers.len(), 1);
    }

    #[test]
    fn decode_synthetic_qr_transparent_background() {
        let conf = make_synthetic_wg_conf();
        let png_bytes = encode_qr_png(&conf, 6, 4, false, true);
        let decoded = decode_qr_from_image_bytes(&png_bytes).unwrap();
        assert_eq!(decoded, conf);
    }

    #[test]
    fn decode_synthetic_qr_inverted_and_cropped() {
        let conf = make_synthetic_wg_conf();
        let png_bytes = encode_qr_png(&conf, 6, 0, true, false);
        let decoded = decode_qr_from_image_bytes(&png_bytes).unwrap();
        assert_eq!(decoded, conf);
    }

    #[test]
    fn decode_synthetic_qr_high_res_downscale() {
        let conf = make_synthetic_wg_conf();
        let png_bytes = encode_qr_png(&conf, 18, 4, false, false);
        let decoded = decode_qr_from_image_bytes(&png_bytes).unwrap();
        assert_eq!(decoded, conf);
    }

    #[test]
    fn decode_rgba_buffer_directly() {
        let conf = make_synthetic_wg_conf();
        let code = QrCode::new(conf.as_bytes()).unwrap();
        let m = code.width();
        let scale = 6usize;
        let quiet = 4usize;
        let w = (m + quiet * 2) * scale;
        let mut rgba = vec![255u8; w * w * 4];
        for y in 0..w {
            for x in 0..w {
                let mx = x / scale;
                let my = y / scale;
                if mx >= quiet && mx < quiet + m && my >= quiet && my < quiet + m {
                    if code[(mx - quiet, my - quiet)] == qrcode::Color::Dark {
                        let i = (y * w + x) * 4;
                        rgba[i] = 10;
                        rgba[i + 1] = 10;
                        rgba[i + 2] = 10;
                        rgba[i + 3] = 255;
                    }
                }
            }
        }
        let decoded = decode_qr_from_rgba(&rgba, w as u32, w as u32).unwrap();
        assert_eq!(decoded, conf);
    }

    #[test]
    fn encode_and_decode_synthetic_qr_roundtrip() {
        let conf = make_synthetic_wg_conf();
        let png_bytes = super::encode_qr_png(&conf, 8, 4).unwrap();
        assert!(png_bytes.len() > 200);
        let decoded = decode_qr_from_image_bytes(&png_bytes).unwrap();
        assert_eq!(decoded, conf);
    }

    #[test]
    fn rejects_blank_and_corrupt_images_safely() {
        // Blank white PNG
        let mut out = Vec::new();
        {
            let mut enc = png::Encoder::new(&mut out, 64, 64);
            enc.set_color(png::ColorType::Rgb);
            enc.set_depth(png::BitDepth::Eight);
            let mut writer = enc.write_header().unwrap();
            writer.write_image_data(&vec![255u8; 64 * 64 * 3]).unwrap();
        }
        assert!(decode_qr_from_image_bytes(&out).is_err());
        assert!(decode_qr_from_image_bytes(&[]).is_err());
        assert!(decode_qr_from_image_bytes(b"not-an-image").is_err());
        assert!(decode_qr_from_rgba(&[0u8; 16], 100, 100).is_err());
    }

    /// Local-only verification test driven by WGLINK_TEST_QR_PATHS (comma-separated).
    /// Prints ONLY redacted WireGuard metadata (never prints keys, PSK, or endpoints).
    #[test]
    #[ignore]
    fn decode_qr_images_from_env() {
        let paths = std::env::var("WGLINK_TEST_QR_PATHS")
            .expect("Set WGLINK_TEST_QR_PATHS to comma-separated local image paths");
        for (idx, raw_path) in paths.split(',').enumerate() {
            let p = raw_path.trim();
            if p.is_empty() {
                continue;
            }
            let bytes = std::fs::read(p).expect("read qr image");
            let text = decode_qr_from_image_bytes(&bytes).expect("decode qr image");
            let cfg = parse_config(&text).expect("validate wireguard config");
            let summary = cfg.to_summary();
            let raw_addrs = crate::config::extract_raw_interface_addresses(&text);
            let first_peer = &summary.peers[0];
            println!(
                "QR[{}] DECODE+VALIDATE OK: addresses={:?} allowedIps={:?} dnsCount={} mtu={:?} peerCount={} hasPsk={} keepalive={:?} hasEndpoint={}",
                idx,
                raw_addrs,
                first_peer.allowed_ips,
                summary.dns.len(),
                summary.mtu,
                summary.peers.len(),
                first_peer.has_preshared_key,
                first_peer.persistent_keepalive,
                first_peer.endpoint.is_some()
            );

            // Optional live handshake test on the selected QR index (in-memory only, zero plaintext file written!)
            if let Ok(hs_idx_str) = std::env::var("WGLINK_QR_HANDSHAKE_IDX") {
                if hs_idx_str.trim().parse::<usize>().ok() == Some(idx) {
                    let mut sv = [0 as libc::c_int; 2];
                    let rc = unsafe {
                        libc::socketpair(
                            libc::AF_UNIX,
                            libc::SOCK_DGRAM | libc::SOCK_NONBLOCK | libc::SOCK_CLOEXEC,
                            0,
                            sv.as_mut_ptr(),
                        )
                    };
                    assert_eq!(rc, 0, "socketpair failed");
                    let (mut eng, _fds) = crate::engine::TunnelEngine::prepare(&text, &[])
                        .expect("prepare from decoded QR failed");
                    eng.start(sv[0]).expect("start from decoded QR failed");
                    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(12);
                    let mut ok = false;
                    while std::time::Instant::now() < deadline {
                        let st = eng.stats();
                        if st.state == crate::engine::TunnelState::Connected as i32 && st.handshakes >= 1 {
                            println!(
                                "QR[{}] LIVE HANDSHAKE OK: state={} handshakes={} lastHandshakeSec={} rttMs={}",
                                idx, st.state_name, st.handshakes, st.last_handshake_sec, st.rtt_ms
                            );
                            ok = true;
                            break;
                        }
                        std::thread::sleep(std::time::Duration::from_millis(200));
                    }
                    eng.stop();
                    unsafe {
                        libc::close(sv[0]);
                        libc::close(sv[1]);
                    }
                    assert!(ok, "QR[{}] live handshake failed", idx);
                }
            }
        }
    }
}
