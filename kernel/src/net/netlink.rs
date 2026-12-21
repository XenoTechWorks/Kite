//! Netlink, as far as a sandbox needs it. bubblewrap, making a network namespace (--unshare-net,
//! which Flatpak asks for apps without network access), brings its loopback device up over a
//! NETLINK_ROUTE socket: it gives `lo` 127.0.0.1 and sets it up. Kite has no network namespaces
//! (the sandbox shares the system's network) and its loopback is always up, so those two requests
//! are acknowledged and change nothing; anything else is refused with EOPNOTSUPP.
//!
//! And anyone may ask what devices and addresses there are (RTM_GETLINK, RTM_GETADDR dumps): glibc
//! does before every name lookup with AI_ADDRCONFIG (getaddrinfo, so curl), to know whether to ask
//! for IPv4 or IPv6 addresses. They're `lo` (127.0.0.1/8) and, when the network is up, `eth0`.

use super::unix::Datagram;
use crate::sys::errno::*;
use alloc::vec::Vec;

const NLMSG_ERROR: u16 = 2;
const NLMSG_DONE: u16 = 3;
const NLM_F_MULTI: u16 = 2;
const NLM_F_ACK: u16 = 4;
const NLM_F_DUMP: u16 = 0x300;
const RTM_NEWLINK: u16 = 16;
const RTM_GETLINK: u16 = 18;
const RTM_NEWADDR: u16 = 20;
const RTM_GETADDR: u16 = 22;
const AF_INET: u8 = 2;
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
        if matches!(kind, RTM_GETLINK | RTM_GETADDR) && flags & NLM_F_DUMP == NLM_F_DUMP {
            // Ifinfomsg and ifaddrmsg both start with the address family asked about (0: any).
            let family = body.first().copied().unwrap_or(0);
            for answer in dump(kind, family, seq, p.tgid) {
                socket.answer(answer);
            }
            at += (len + 3) & !3;
            continue;
        }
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

/// The devices there are: (index, name, type, flags, hardware address, IPv4 address, prefix).
fn devices() -> Vec<(u32, &'static [u8], u16, u32, [u8; 6], [u8; 4], u8)> {
    const IFF_UP: u32 = 1;
    const IFF_BROADCAST: u32 = 2;
    const IFF_LOOPBACK: u32 = 8;
    const IFF_RUNNING: u32 = 0x40;
    const IFF_MULTICAST: u32 = 0x1000;
    let mut list = alloc::vec![(LOOPBACK_INDEX, &b"lo"[..], 772, IFF_UP | IFF_LOOPBACK | IFF_RUNNING, [0; 6], [127, 0, 0, 1], 8)];
    if super::up() {
        let c = super::config();
        let prefix = u32::from_be_bytes(c.netmask).count_ones() as u8;
        list.push((2, &b"eth0"[..], 1, IFF_UP | IFF_BROADCAST | IFF_RUNNING | IFF_MULTICAST, c.mac, c.ip, prefix));
    }
    list
}

/// A dump's answers: a message for each device (RTM_GETLINK) or IPv4 address (RTM_GETADDR), then
/// NLMSG_DONE. They come from the kernel (address 0) to the asking process.
fn dump(kind: u16, family: u8, seq: &[u8], pid: u32) -> Vec<Vec<u8>> {
    let mut out = Vec::new();
    for (index, name, hw_type, if_flags, mac, ip, prefix) in devices() {
        let mut m = Vec::new();
        if kind == RTM_GETLINK {
            m.extend_from_slice(&[0, 0]); // family, padding
            m.extend_from_slice(&hw_type.to_le_bytes());
            m.extend_from_slice(&(index as i32).to_le_bytes());
            m.extend_from_slice(&if_flags.to_le_bytes());
            m.extend_from_slice(&0u32.to_le_bytes()); // change
            attribute(&mut m, 3, &[name, &[0]].concat()); // IFLA_IFNAME
            attribute(&mut m, 4, &(if index == LOOPBACK_INDEX { 65536u32 } else { 1500u32 }).to_le_bytes()); // IFLA_MTU
            attribute(&mut m, 1, &mac); // IFLA_ADDRESS
        } else {
            if family != 0 && family != AF_INET {
                continue; // no IPv6 addresses
            }
            let scope = if index == LOOPBACK_INDEX { 254 } else { 0 }; // host, universe
            m.extend_from_slice(&[AF_INET, prefix, 0x80, scope]); // IFA_F_PERMANENT
            m.extend_from_slice(&index.to_le_bytes());
            attribute(&mut m, 1, &ip); // IFA_ADDRESS
            attribute(&mut m, 2, &ip); // IFA_LOCAL
            attribute(&mut m, 3, &[name, &[0]].concat()); // IFA_LABEL
        }
        let new = if kind == RTM_GETLINK { RTM_NEWLINK } else { RTM_NEWADDR };
        out.push(message(new, NLM_F_MULTI, seq, pid, &m));
    }
    out.push(message(NLMSG_DONE, NLM_F_MULTI, seq, pid, &0i32.to_le_bytes()));
    out
}

fn message(kind: u16, flags: u16, seq: &[u8], pid: u32, body: &[u8]) -> Vec<u8> {
    let mut m = Vec::with_capacity(16 + body.len());
    m.extend_from_slice(&((16 + body.len()) as u32).to_le_bytes());
    m.extend_from_slice(&kind.to_le_bytes());
    m.extend_from_slice(&flags.to_le_bytes());
    m.extend_from_slice(seq);
    m.extend_from_slice(&pid.to_le_bytes());
    m.extend_from_slice(body);
    m
}

/// A route attribute (struct rtattr): its length, its type, the value, padded to 4 bytes.
fn attribute(m: &mut Vec<u8>, kind: u16, value: &[u8]) {
    m.extend_from_slice(&((4 + value.len()) as u16).to_le_bytes());
    m.extend_from_slice(&kind.to_le_bytes());
    m.extend_from_slice(value);
    while m.len() % 4 != 0 {
        m.push(0);
    }
}
