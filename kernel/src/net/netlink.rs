//! Netlink, as far as a sandbox needs it. bubblewrap, making a network namespace (--unshare-net,
//! which Flatpak asks for apps without network access), brings its loopback device up over a
//! NETLINK_ROUTE socket: it gives `lo` 127.0.0.1 and sets it up. Kite has no network namespaces
//! (the sandbox shares the system's network) and its loopback is always up, so those two requests
//! are acknowledged and change nothing; anything else is refused with EOPNOTSUPP.

use super::unix::Datagram;
use crate::sys::errno::*;
use alloc::vec::Vec;

const NLMSG_ERROR: u16 = 2;
const NLM_F_ACK: u16 = 4;
const RTM_NEWLINK: u16 = 16;
const RTM_NEWADDR: u16 = 20;
/// The loopback device's number (if_nametoindex("lo")).
pub const LOOPBACK_INDEX: u32 = 1;

/// Answers the requests in `data` (one or more netlink messages) on `socket`.
pub fn request(socket: &Datagram, data: &[u8]) -> Result<usize, Errno> {
    let p = crate::proc::current();
    let allowed = p.creds.is_root() || p.sandbox.userns;
    let mut at = 0;
    while at + 16 <= data.len() {
        let len = u32::from_le_bytes(data[at..at + 4].try_into().unwrap()) as usize;
        if len < 16 || at + len > data.len() {
            return Err(EINVAL);
        }
        let header = &data[at..at + 16];
        let kind = u16::from_le_bytes([header[4], header[5]]);
        let flags = u16::from_le_bytes([header[6], header[7]]);
        let seq = &header[8..12];
        let body = &data[at + 16..at + len];
        // Both ifinfomsg and ifaddrmsg have the device's number at byte 4.
        let index = body.get(4..8).map(|b| u32::from_le_bytes(b.try_into().unwrap()));
        let error: i32 = match kind {
            _ if !allowed => -(EPERM as i32),
            RTM_NEWLINK | RTM_NEWADDR if index == Some(LOOPBACK_INDEX) => 0,
            _ => -(EOPNOTSUPP as i32),
        };
        if error != 0 || flags & NLM_F_ACK != 0 {
            // NLMSG_ERROR: our header, the error (0 for an acknowledgement), and the request's header.
            let mut answer = Vec::with_capacity(36);
            answer.extend_from_slice(&36u32.to_le_bytes());
            answer.extend_from_slice(&NLMSG_ERROR.to_le_bytes());
            answer.extend_from_slice(&0x100u16.to_le_bytes()); // NLM_F_CAPPED: only the header comes back
            answer.extend_from_slice(seq);
            answer.extend_from_slice(&p.tgid.to_le_bytes());
            answer.extend_from_slice(&error.to_le_bytes());
            answer.extend_from_slice(header);
            socket.answer(answer);
        }
        at += (len + 3) & !3;
    }
    Ok(data.len())
}
