//! Minimal, zero-dependency RFC 6455 WebSocket helpers (handshake + text/ping/pong/close frames)
//! used by Kestrel's local loopback WebDriver BiDi server and optional Lightpanda CDP sidecar client.

use base64::{engine::general_purpose::STANDARD as B64, Engine as _};
use rand_core::{OsRng, RngCore};
use std::io::{self, BufReader, IoSlice, Read, Write};
use std::net::TcpStream;

const WS_GUID: &str = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";

/// Pure-Rust FIPS 180-4 SHA-1 used strictly for RFC 6455 `Sec-WebSocket-Accept` handshake derivation.
pub fn sha1_digest(data: &[u8]) -> [u8; 20] {
    let mut h0: u32 = 0x6745_2301;
    let mut h1: u32 = 0xEFCD_AB89;
    let mut h2: u32 = 0x98BA_DCFE;
    let mut h3: u32 = 0x1032_5476;
    let mut h4: u32 = 0xC3D2_E1F0;

    let bit_len = (data.len() as u64) * 8;
    let mut msg = Vec::with_capacity(data.len() + 72);
    msg.extend_from_slice(data);
    msg.push(0x80);
    while (msg.len() % 64) != 56 {
        msg.push(0);
    }
    msg.extend_from_slice(&bit_len.to_be_bytes());

    for chunk in msg.chunks_exact(64) {
        let mut w = [0u32; 80];
        for i in 0..16 {
            w[i] = u32::from_be_bytes([
                chunk[i * 4],
                chunk[i * 4 + 1],
                chunk[i * 4 + 2],
                chunk[i * 4 + 3],
            ]);
        }
        for i in 16..80 {
            w[i] = (w[i - 3] ^ w[i - 8] ^ w[i - 14] ^ w[i - 16]).rotate_left(1);
        }

        let (mut a, mut b, mut c, mut d, mut e) = (h0, h1, h2, h3, h4);
        for (i, word) in w.iter().enumerate() {
            let (f, k) = match i {
                0..=19 => ((b & c) | ((!b) & d), 0x5A82_7999u32),
                20..=39 => (b ^ c ^ d, 0x6ED9_EBA1u32),
                40..=59 => ((b & c) | (b & d) | (c & d), 0x8F1B_BCDCu32),
                _ => (b ^ c ^ d, 0xCA62_C1D6u32),
            };
            let temp = a
                .rotate_left(5)
                .wrapping_add(f)
                .wrapping_add(e)
                .wrapping_add(k)
                .wrapping_add(*word);
            e = d;
            d = c;
            c = b.rotate_left(30);
            b = a;
            a = temp;
        }
        h0 = h0.wrapping_add(a);
        h1 = h1.wrapping_add(b);
        h2 = h2.wrapping_add(c);
        h3 = h3.wrapping_add(d);
        h4 = h4.wrapping_add(e);
    }

    let mut out = [0u8; 20];
    out[0..4].copy_from_slice(&h0.to_be_bytes());
    out[4..8].copy_from_slice(&h1.to_be_bytes());
    out[8..12].copy_from_slice(&h2.to_be_bytes());
    out[12..16].copy_from_slice(&h3.to_be_bytes());
    out[16..20].copy_from_slice(&h4.to_be_bytes());
    out
}

pub fn compute_accept_key(client_key: &str) -> String {
    let mut input = String::with_capacity(client_key.len() + WS_GUID.len());
    input.push_str(client_key.trim());
    input.push_str(WS_GUID);
    B64.encode(sha1_digest(input.as_bytes()))
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum WsMessage {
    Text(String),
    Ping(Vec<u8>),
    Pong(Vec<u8>),
    Close,
}

fn write_all_vectored(stream: &mut TcpStream, mut a: &[u8], mut b: &[u8]) -> io::Result<()> {
    while !a.is_empty() || !b.is_empty() {
        let written = if a.is_empty() {
            stream.write(b)?
        } else if b.is_empty() {
            stream.write(a)?
        } else {
            stream.write_vectored(&[IoSlice::new(a), IoSlice::new(b)])?
        };
        if written == 0 {
            return Err(io::Error::new(io::ErrorKind::WriteZero, "failed to write WebSocket frame"));
        }
        if written < a.len() {
            a = &a[written..];
        } else {
            let rem = written - a.len();
            a = &[];
            b = &b[rem..];
        }
    }
    Ok(())
}

pub fn write_frame_unflushed(stream: &mut TcpStream, opcode: u8, payload: &[u8], mask: bool) -> io::Result<()> {
    let mut header = [0u8; 14];
    let mut hlen = 2;
    header[0] = 0x80 | (opcode & 0x0F);
    let mask_bit = if mask { 0x80 } else { 0x00 };
    let len = payload.len();
    if len <= 125 {
        header[1] = mask_bit | len as u8;
    } else if len <= 65535 {
        header[1] = mask_bit | 126;
        header[2..4].copy_from_slice(&(len as u16).to_be_bytes());
        hlen = 4;
    } else {
        header[1] = mask_bit | 127;
        header[2..10].copy_from_slice(&(len as u64).to_be_bytes());
        hlen = 10;
    }

    if mask {
        let mut mask_key = [0u8; 4];
        OsRng.fill_bytes(&mut mask_key);
        header[hlen..hlen + 4].copy_from_slice(&mask_key);
        hlen += 4;
        stream.write_all(&header[..hlen])?;
        // Mask in fixed stack chunks to avoid duplicating the entire payload on the heap.
        let mut buf = [0u8; 8192];
        let mut offset = 0;
        while offset < payload.len() {
            let take = (payload.len() - offset).min(buf.len());
            for i in 0..take {
                buf[i] = payload[offset + i] ^ mask_key[(offset + i) & 3];
            }
            stream.write_all(&buf[..take])?;
            offset += take;
        }
    } else {
        write_all_vectored(stream, &header[..hlen], payload)?;
    }
    Ok(())
}

pub fn write_frame(stream: &mut TcpStream, opcode: u8, payload: &[u8], mask: bool) -> io::Result<()> {
    write_frame_unflushed(stream, opcode, payload, mask)?;
    stream.flush()
}

pub fn write_text_unflushed(stream: &mut TcpStream, text: &str, mask: bool) -> io::Result<()> {
    write_frame_unflushed(stream, 0x1, text.as_bytes(), mask)
}

pub fn write_text(stream: &mut TcpStream, text: &str, mask: bool) -> io::Result<()> {
    write_frame(stream, 0x1, text.as_bytes(), mask)
}

pub fn read_frame(stream: &mut impl Read, max_payload: usize) -> io::Result<WsMessage> {
    read_frame_inner(stream, max_payload, false)
}

pub fn read_server_frame(stream: &mut impl Read, max_payload: usize) -> io::Result<WsMessage> {
    read_frame_inner(stream, max_payload, true)
}

fn read_single_frame(stream: &mut impl Read, max_payload: usize, require_masked: bool) -> io::Result<(bool, u8, Vec<u8>)> {
    let mut hdr = [0u8; 2];
    stream.read_exact(&mut hdr)?;
    let fin = (hdr[0] & 0x80) != 0;
    let opcode = hdr[0] & 0x0F;
    let masked = (hdr[1] & 0x80) != 0;
    if require_masked && !masked {
        return Err(io::Error::new(io::ErrorKind::InvalidData, "RFC 6455 requires masked client frames"));
    }
    let mut len = (hdr[1] & 0x7F) as usize;
    if len == 126 {
        let mut ext = [0u8; 2];
        stream.read_exact(&mut ext)?;
        len = u16::from_be_bytes(ext) as usize;
    } else if len == 127 {
        let mut ext = [0u8; 8];
        stream.read_exact(&mut ext)?;
        len = usize::try_from(u64::from_be_bytes(ext))
            .map_err(|_| io::Error::new(io::ErrorKind::InvalidData, "WebSocket frame exceeds limit"))?;
    }
    if len > max_payload {
        return Err(io::Error::new(io::ErrorKind::InvalidData, "WebSocket frame exceeds limit"));
    }
    let mask_key = if masked {
        let mut mk = [0u8; 4];
        stream.read_exact(&mut mk)?;
        Some(mk)
    } else {
        None
    };
    let mut payload = vec![0u8; len];
    if len > 0 {
        stream.read_exact(&mut payload)?;
    }
    if let Some(mk) = mask_key {
        for (i, b) in payload.iter_mut().enumerate() {
            *b ^= mk[i & 3];
        }
    }
    Ok((fin, opcode, payload))
}

fn bytes_into_string_lossy(buf: Vec<u8>) -> String {
    String::from_utf8(buf)
        .unwrap_or_else(|e| String::from_utf8_lossy(e.as_bytes()).into_owned())
}

const MAX_CONTINUATION_FRAMES: usize = 1024;

fn read_frame_inner(stream: &mut impl Read, max_payload: usize, require_masked: bool) -> io::Result<WsMessage> {
    let mut frag_opcode: Option<u8> = None;
    let mut frag_buf: Vec<u8> = Vec::new();
    let mut frag_count: usize = 0;
    loop {
        let remaining = max_payload.saturating_sub(frag_buf.len());
        let (fin, opcode, payload) = read_single_frame(stream, remaining, require_masked)?;
        match opcode {
            0x8..=0xA => {
                if !fin || payload.len() > 125 {
                    return Err(io::Error::new(io::ErrorKind::InvalidData, "Invalid WebSocket control frame"));
                }
                if opcode == 0x8 {
                    return Ok(WsMessage::Close);
                }
                if frag_opcode.is_none() {
                    return Ok(if opcode == 0x9 {
                        WsMessage::Ping(payload)
                    } else {
                        WsMessage::Pong(payload)
                    });
                }
                continue;
            }
            0x1 | 0x2 => {
                if frag_opcode.is_some() {
                    return Err(io::Error::new(io::ErrorKind::InvalidData, "Unexpected data frame during fragmentation"));
                }
                if fin {
                    return Ok(WsMessage::Text(bytes_into_string_lossy(payload)));
                }
                frag_opcode = Some(opcode);
                frag_buf = payload;
                frag_count = 0;
            }
            0x0 => {
                if frag_opcode.is_none() {
                    return Err(io::Error::new(io::ErrorKind::InvalidData, "Unexpected continuation frame"));
                }
                frag_count += 1;
                if frag_count > MAX_CONTINUATION_FRAMES {
                    return Err(io::Error::new(io::ErrorKind::InvalidData, "Too many WebSocket continuation frames"));
                }
                if frag_buf.len().saturating_add(payload.len()) > max_payload {
                    return Err(io::Error::new(io::ErrorKind::InvalidData, "Fragmented WebSocket message exceeds limit"));
                }
                frag_buf.extend_from_slice(&payload);
                if fin {
                    return Ok(WsMessage::Text(bytes_into_string_lossy(frag_buf)));
                }
            }
            _ => return Err(io::Error::new(io::ErrorKind::InvalidData, "Unsupported WebSocket opcode")),
        }
    }
}

/// Performs an RFC 6455 client WebSocket upgrade against a loopback CDP endpoint (e.g., Lightpanda).
pub fn client_connect(addr: &str, path: &str) -> io::Result<TcpStream> {
    if addr.bytes().any(|b| b < 0x20 || b == 0x7f) || path.bytes().any(|b| b < 0x20 || b == 0x7f) {
        return Err(io::Error::new(io::ErrorKind::InvalidInput, "Control characters rejected in WebSocket request"));
    }
    let mut stream = TcpStream::connect(addr)?;
    stream.set_read_timeout(Some(std::time::Duration::from_secs(10)))?;
    stream.set_write_timeout(Some(std::time::Duration::from_secs(10)))?;
    let mut nonce = [0u8; 16];
    OsRng.fill_bytes(&mut nonce);
    let key = B64.encode(nonce);
    let req = format!(
        "GET {} HTTP/1.1\r\nHost: {}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: {}\r\nSec-WebSocket-Version: 13\r\n\r\n",
        path, addr, key
    );
    stream.write_all(req.as_bytes())?;
    stream.flush()?;

    let mut reader = BufReader::new(&mut stream);
    let mut status = String::new();
    crate::util::read_bounded_line(&mut reader, &mut status, crate::util::MAX_HTTP_HEADER_LINE_BYTES)?;
    let status_code = status.split_whitespace().nth(1).unwrap_or("");
    if !status.starts_with("HTTP/1.1 ") || status_code != "101" {
        return Err(io::Error::new(io::ErrorKind::ConnectionRefused, format!("WS upgrade failed: {}", status.trim())));
    }
    let expected = compute_accept_key(&key);
    let mut accepted = false;
    let mut line = String::new();
    for _ in 0..64 {
        if crate::util::read_bounded_line(&mut reader, &mut line, crate::util::MAX_HTTP_HEADER_LINE_BYTES)? == 0
            || line == "\r\n"
            || line == "\n"
        {
            break;
        }
        if let Some((k, v)) = line.split_once(':') {
            if k.trim().eq_ignore_ascii_case("sec-websocket-accept") && v.trim() == expected {
                accepted = true;
            }
        }
    }
    drop(reader);
    if !accepted {
        return Err(io::Error::new(io::ErrorKind::InvalidData, "Invalid Sec-WebSocket-Accept"));
    }
    Ok(stream)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rfc6455_accept_key_vector() {
        assert_eq!(
            compute_accept_key("dGhlIHNhbXBsZSBub25jZQ=="),
            "s3pPLMBiTxaQ9kYGzzhZRbK+xOo="
        );
    }

    #[test]
    fn roundtrips_masked_and_unmasked_frames() {
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = listener.local_addr().unwrap();
        let t = std::thread::spawn(move || {
            let (mut s, _) = listener.accept().unwrap();
            let msg = read_frame(&mut s, 65536).unwrap();
            assert_eq!(msg, WsMessage::Text("{\"ping\":1}".into()));
            write_text(&mut s, "{\"pong\":1}", false).unwrap();
        });
        let mut c = TcpStream::connect(addr).unwrap();
        write_text(&mut c, "{\"ping\":1}", true).unwrap();
        let reply = read_frame(&mut c, 65536).unwrap();
        assert_eq!(reply, WsMessage::Text("{\"pong\":1}".into()));
        t.join().unwrap();
    }
}
