//! `host.net.sse` — turn `text/event-stream` bytes into events.
//!
//! `push` never touches a socket and reads no clock: text in, events out. That is
//! what lets the frame rules be checked against a string literal.

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Event {
    pub event: String,
    pub data: String,
}

/// Bytes arrive cut wherever the network felt like it, and a frame only exists
/// once its blank line does. So the run after the last blank line stays in
/// `buffer` and is re-read next call — which is also why no field state has to
/// survive across calls.
pub fn push(buffer: &mut String, chunk: &str) -> Vec<Event> {
    buffer.push_str(chunk);
    let Some(end) = last_frame_end(buffer) else {
        return Vec::new();
    };
    let rest = buffer.split_off(end);
    let events = parse(buffer);
    *buffer = rest;
    events
}

fn last_frame_end(text: &str) -> Option<usize> {
    let mut end = None;
    let mut start = 0;
    while let Some(nl) = text[start..].find('\n') {
        let line = &text[start..start + nl];
        start += nl + 1;
        if line.is_empty() || line == "\r" {
            end = Some(start);
        }
    }
    end
}

fn parse(head: &str) -> Vec<Event> {
    let mut events = Vec::new();
    let mut name = String::new();
    let mut data: Option<String> = None;

    for line in head.split('\n') {
        let line = line.strip_suffix('\r').unwrap_or(line);
        if line.is_empty() {
            if let Some(data) = data.take() {
                events.push(Event {
                    // `message` is the spec's default, and OpenAI-shaped streams
                    // never send an `event:` line at all.
                    event: if name.is_empty() { "message".to_owned() } else { name.clone() },
                    data,
                });
            }
            name.clear();
            continue;
        }
        // A bare `data` with no colon is a field with an empty value.
        let (field, value) = match line.split_once(':') {
            Some((field, value)) => (field, value.strip_prefix(' ').unwrap_or(value)),
            None => (line, ""),
        };
        match field {
            "data" => match &mut data {
                // `\n` is joined in even when the line is empty: `data:` alone
                // still occupies a line, so `data:\ndata: b` is "\nb".
                Some(data) => {
                    data.push('\n');
                    data.push_str(value);
                }
                None => data = Some(value.to_owned()),
            },
            "event" => name = value.to_owned(),
            _ => {}
        }
    }
    events
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Text in, `(event, data)` pairs out, plus whatever must still sit in the
    /// buffer. Every case is a literal — no socket, no clock.
    fn check(chunks: &[&str], expect: &[(&str, &str)], rest: &str) {
        let mut buf = String::new();
        let got: Vec<Event> = chunks.iter().flat_map(|c| push(&mut buf, c)).collect();
        let got: Vec<(&str, &str)> = got.iter().map(|e| (e.event.as_str(), e.data.as_str())).collect();
        assert!(got == expect && buf == rest, "{chunks:?} -> {got:?} / leftover {buf:?}");
    }

    #[test]
    fn frames_survive_every_way_the_network_can_cut_them() {
        const M: &str = "message";
        check(&["data: hel", "lo\n"], &[], "data: hello\n");
        check(&["data: hel", "lo\n", "\n"], &[(M, "hello")], "");
        check(&["data: hel", "lo\n\n"], &[(M, "hello")], "");
        check(&["data: a\n\ndata: b\n\n"], &[(M, "a"), (M, "b")], "");
        check(&["data: a\n\ndata: par"], &[(M, "a")], "data: par");
        check(&["data: a\n\ndata: par", "tial\n\n"], &[(M, "a"), (M, "partial")], "");
        check(&["data: one\ndata: two\n\n"], &[(M, "one\ntwo")], "");
        check(&["data:\ndata: b\n\n"], &[(M, "\nb")], "");
        check(&["data:\n\n"], &[(M, "")], "");
        check(&["data:  two\n\n"], &[(M, " two")], "");
        check(&["event: delta\ndata: x\n\ndata: y\n\n"], &[("delta", "x"), (M, "y")], "");
        check(&[": ping\r\nevent: done\r\ndata: [DONE]\r", "\n\r", "\n"], &[("done", "[DONE]")], "");
        check(&["event: ping\n\n"], &[], "");
    }
}
