use base64::{engine::general_purpose::STANDARD, Engine};
use pulldown_cmark::{Event, Options, Parser, Tag};
use rustix::fs::{open, openat, Mode, OFlags};
use serde_json::{json, Value};
use std::fs::File;
use std::io::{self, Read, Seek, SeekFrom};
use std::path::{Component, Path};

pub(crate) const MAX_BYTES: u64 = 16 * 1024 * 1024;
pub(crate) const CHUNK_SIZE: usize = 384 * 1024;

#[derive(Debug, thiserror::Error)]
pub enum AttachmentError {
    #[error("Attachment is not an allowed file in this session")]
    Invalid,
    #[error("Attachment exceeds the 16 MiB limit")]
    TooLarge,
    #[error("Cannot open attachment: {0}")]
    Open(#[from] rustix::io::Errno),
    #[error("Cannot read attachment: {0}")]
    Read(#[from] io::Error),
}

// Input data belongs in the message store, never in a replay event or WebSocket notification.
pub(crate) fn strip_input_data(params: &mut Value) {
    let Some(update) = params.get_mut("update") else {
        return;
    };
    if update["sessionUpdate"] == "user_message_chunk" && update["content"]["type"] == "image" {
        update["content"] = json!({"type":"text","text":""});
    }
    if let Some(fields) = update.as_object_mut() {
        fields.remove("inputImages");
    }
    if let Some(items) = update.get_mut("items").and_then(Value::as_array_mut) {
        for item in items.iter_mut().filter_map(Value::as_object_mut) {
            item.remove("inputImages");
        }
    }
}

pub(crate) fn user_message(blocks: &[Value]) -> Value {
    let mut texts = Vec::new();
    let mut images = Vec::new();
    for block in blocks {
        match block["type"].as_str() {
            Some("image" | "localImage") => images.push(block.clone()),
            _ => {
                if let Some(text) = block["text"].as_str().or_else(|| block["name"].as_str()) {
                    texts.push(text)
                }
            }
        }
    }
    let mut text = texts.join("\n");
    let mut update = json!({"sessionUpdate":"user_message_chunk"});
    if !images.is_empty() {
        // Only recognize the old paste-UUID suffix when matching image blocks are present.
        let (body, suffix) = text.rsplit_once("\n\n").unwrap_or(("", &text));
        if let Some(names) = suffix
            .strip_prefix("[Attachments: ")
            .and_then(|v| v.strip_suffix(']'))
        {
            let names: Vec<_> = names.split(", ").collect();
            if names.len() == images.len()
                && names.iter().all(|s| {
                    s.strip_prefix("paste-")
                        .and_then(|s| s.strip_suffix(".png"))
                        .is_some_and(|id| id.len() == 36 && uuid::Uuid::parse_str(id).is_ok())
                })
            {
                text.truncate(body.len());
            }
        }
    }
    update["inputImages"] = Value::Array(images);
    update["content"] = json!({"type":"text","text":text});
    update
}

// Only embedded images are eligible. Never open a supplied file path or fetch a remote URL.
pub(crate) fn input_bytes(block: &Value) -> Option<(&'static str, Vec<u8>)> {
    if block["type"] != "image" {
        return None;
    }
    let (mime, data) = if let Some(url) = block["url"].as_str() {
        url.strip_prefix("data:")?.split_once(";base64,")?
    } else {
        (block["mimeType"].as_str()?, block["data"].as_str()?)
    };
    let ext = match mime {
        "image/png" => "png",
        "image/jpeg" => "jpg",
        "image/webp" => "webp",
        "image/gif" => "gif",
        _ => return None,
    };
    if data.len() > (MAX_BYTES as usize).div_ceil(3) * 4 {
        return None;
    }
    let bytes = STANDARD.decode(data).ok()?;
    (!bytes.is_empty() && bytes.len() <= MAX_BYTES as usize).then_some((ext, bytes))
}

// A citation carries a literal path, unlike a URL in a Markdown destination.
fn directive_path(line: &str) -> Option<String> {
    if let Some(legacy) = line.strip_prefix("【F:") {
        let (path, lines) = legacy.split_once('】')?.0.split_once("†L")?;
        let valid = |number: &str| number.parse::<u32>().is_ok_and(|n| n > 0);
        let (start, end) = lines.split_once("-L").unwrap_or((lines, lines));
        return (valid(start) && valid(end)).then(|| path.to_owned());
    }
    let (name, mut rest) = line.split_once('{')?;
    let key = match name {
        ":codex-file-citation" | "::codex-file-citation" => "path",
        "::code-comment" | "::codex-inline-vis" => "file",
        _ => return None,
    };
    let mut path = None;
    let mut keys = std::collections::HashSet::new();
    loop {
        rest = rest.trim_start_matches([' ', '\t']);
        if rest.starts_with('}') {
            return path;
        }
        let (key_name, value) = rest.split_once('=')?;
        if key_name.is_empty()
            || !key_name
                .bytes()
                .all(|c| c.is_ascii_alphanumeric() || c == b'_' || c == b'-')
            || !keys.insert(key_name)
        {
            return None;
        }
        if value.starts_with('"') {
            let mut json = serde_json::Deserializer::from_str(value).into_iter::<String>();
            let decoded = json.next()?.ok()?;
            if key_name == key {
                path = Some(decoded);
            }
            rest = &value[json.byte_offset()..];
        } else {
            let end = value.find([' ', '\t', '}'])?;
            if end == 0 || key_name == key || value[..end].contains(['{', '"']) {
                return None;
            }
            rest = &value[end..];
        }
        if !rest.starts_with([' ', '\t', '}']) {
            return None;
        }
    }
}

fn references(text: &str, path: &str) -> bool {
    let mut code = false;
    for (event, range) in Parser::new_ext(text, Options::ENABLE_TABLES).into_offset_iter() {
        match event {
            Event::Start(Tag::CodeBlock(_)) => code = true,
            Event::End(pulldown_cmark::TagEnd::CodeBlock) => code = false,
            Event::Start(Tag::Link { dest_url, .. } | Tag::Image { dest_url, .. }) => {
                // Split before decoding so %23 in a filename stays part of the path.
                let url = dest_url.split(['#', '?']).next().unwrap_or_default();
                let destination = url
                    .strip_prefix("file://")
                    .or_else(|| url.strip_prefix("sandbox:"))
                    .or_else(|| url.strip_prefix("codex-file-mention://"));
                if destination.is_some_and(|s| !s.starts_with('/') || s.starts_with("//")) {
                    continue;
                }
                if percent_encoding::percent_decode_str(destination.unwrap_or(url))
                    .decode_utf8()
                    .is_ok_and(|s| s == path)
                {
                    return true;
                }
            }
            Event::Text(_) if !code => {
                // Use source offsets: brackets and emphasis inside filenames can split text events.
                for (offset, _) in text[range.clone()].match_indices([':', '【']) {
                    let start = range.start + offset;
                    let source = &text[start..];
                    if !(source.starts_with(":codex-")
                        || source.starts_with("::codex-")
                        || source.starts_with("::code-comment{")
                        || source.starts_with("【F:"))
                        || text[..start].ends_with(['\\', ':'])
                    {
                        continue;
                    }
                    if directive_path(source.lines().next().unwrap_or_default()).as_deref()
                        == Some(path)
                    {
                        return true;
                    }
                }
            }
            _ => {}
        }
    }
    false
}

pub(crate) fn chunk<'a>(
    root: &Path,
    mut extra_roots: impl Iterator<Item = &'a Path>,
    text: &str,
    path: &str,
    archived: Option<&Path>,
    offset: u64,
) -> Result<Value, AttachmentError> {
    if !root.is_absolute()
        || root.parent().is_none()
        || path.len() > 4096
        || !references(text, path)
    {
        return Err(AttachmentError::Invalid);
    }
    // Verify the original link above, then apply all file checks to the saved copy.
    let requested = match archived {
        Some(file) if file.is_absolute() => file,
        Some(_) => return Err(AttachmentError::Invalid),
        None => Path::new(path),
    };
    let flags = OFlags::RDONLY | OFlags::CLOEXEC | OFlags::NOFOLLOW | OFlags::NONBLOCK;
    let directory = flags | OFlags::DIRECTORY;
    // Relative links always resolve in the session cwd. Never search for a matching basename.
    let (mut parent, relative) = if !requested.is_absolute() || requested.starts_with(root) {
        let relative = requested.strip_prefix(root).unwrap_or(requested);
        (open(root, directory, Mode::empty())?, relative)
    } else {
        let extra = extra_roots
            .find(|dir| dir.is_absolute() && dir.parent().is_some() && requested.starts_with(dir))
            .ok_or(AttachmentError::Invalid)?;
        // Walk even the authorized prefix without following symlinks. It may have been replaced.
        let mut parent = open("/", directory, Mode::empty())?;
        for component in extra.components().skip(1) {
            let Component::Normal(name) = component else {
                return Err(AttachmentError::Invalid);
            };
            parent = openat(&parent, name, directory, Mode::empty())?;
        }
        let relative = requested
            .strip_prefix(extra)
            .map_err(|_| AttachmentError::Invalid)?;
        (parent, relative)
    };
    let mut components = relative.components().peekable();
    while let Some(component) = components.next() {
        if component == Component::CurDir {
            continue;
        }
        let Component::Normal(name) = component else {
            return Err(AttachmentError::Invalid);
        };
        if name.as_encoded_bytes().starts_with(b".") {
            return Err(AttachmentError::Invalid);
        }
        let mode = if components.peek().is_some() {
            flags | OFlags::DIRECTORY
        } else {
            flags
        };
        parent = openat(&parent, name, mode, Mode::empty())?;
    }
    let mut file = File::from(parent);
    let metadata = file.metadata()?;
    let total = metadata.len();
    if !metadata.is_file() || offset > total {
        return Err(AttachmentError::Invalid);
    }
    if total > MAX_BYTES {
        return Err(AttachmentError::TooLarge);
    }
    file.seek(SeekFrom::Start(offset))?;
    let mut bytes = vec![0; CHUNK_SIZE.min((total - offset) as usize)];
    file.read_exact(&mut bytes)?;
    Ok(json!({"total": total, "data": STANDARD.encode(bytes)}))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn chunk(root: &Path, text: &str, path: &str, offset: u64) -> Result<Value, AttachmentError> {
        super::chunk(root, std::iter::empty(), text, path, None, offset)
    }

    #[test]
    fn extra_directories_require_an_absolute_link_and_cannot_be_redirected() {
        let tmp = tempfile::tempdir().unwrap();
        let base = tmp.path().canonicalize().unwrap();
        let cwd = base.join("workspace");
        let reports = base.join("reports");
        std::fs::create_dir(&cwd).unwrap();
        std::fs::create_dir(&reports).unwrap();
        let file = reports.join("report.md");
        std::fs::write(&file, b"abcdef").unwrap();
        let path = file.to_str().unwrap();
        let read = |root: &Path, name: &str| {
            super::chunk(
                &cwd,
                [root].into_iter(),
                &format!("[report]({name})"),
                name,
                None,
                2,
            )
        };
        assert_eq!(
            read(&reports, path).unwrap()["data"],
            STANDARD.encode(b"cdef")
        );
        assert!(read(&reports, "report.md").is_err());
        assert!(read(Path::new("/"), path).is_err());
        let moved = base.join("moved");
        std::fs::rename(&reports, &moved).unwrap();
        std::os::unix::fs::symlink(moved, &reports).unwrap();
        assert!(read(&reports, path).is_err());
    }

    #[test]
    fn only_serves_referenced_workspace_files() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        std::fs::write(root.join("metrics.json"), b"{}").unwrap();
        assert_eq!(
            chunk(root, "[data](metrics.json)", "metrics.json", 0).unwrap()["total"],
            2
        );
        let file = root.join("a b.png");
        std::fs::write(&file, b"sample").unwrap();
        let text = format!(
            "![test](a%20b.png) [same]({})",
            file.display().to_string().replace(' ', "%20")
        );
        assert_eq!(
            chunk(root, &text, "a b.png", 1).unwrap()["data"],
            "YW1wbGU="
        );
        assert_eq!(
            chunk(root, &text, file.to_str().unwrap(), 0).unwrap()["total"],
            6
        );
        assert!(chunk(root, "plain a b.png", "a b.png", 0).is_err());
        assert!(chunk(root, &text, "a b.png", 8).is_err());
        std::fs::write(root.join("key"), b"private").unwrap();
        assert!(chunk(root, "[other](other)", "key", 0).is_err());
        assert!(chunk(root, "[x](../a.png)", "../a.png", 0).is_err());
        #[cfg(unix)]
        {
            std::os::unix::fs::symlink(&file, root.join("other.png")).unwrap();
            assert!(chunk(root, "[x](other.png)", "other.png", 0).is_err());
        }
    }

    #[test]
    fn codex_references_require_an_exact_file_outside_code() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let file = root.join("水波 #1 [a].pdf");
        let path = file.to_str().unwrap();
        std::fs::write(&file, b"sample").unwrap();
        let output = format!(r#":codex-file-citation{{path="{path}" purpose="output"}}"#);
        for text in [
            format!("**PDF**\n\n{output}\n\n正文"),
            format!(
                r#"见 :codex-file-citation{{purpose="source" path="{path}" line_range_start=7}}"#
            ),
            format!(r#"::code-comment{{title="Review" body="Check {{x}}" file="{path}" start=1}}"#),
            format!(r#"::codex-inline-vis{{file="{path}"}}"#),
            format!("【F:{path}†L7-L9】"),
        ] {
            assert_eq!(
                chunk(root, &text, path, 1).unwrap()["data"],
                "YW1wbGU=",
                "{text}"
            );
        }
        for text in [
            format!("`{output}`"),
            format!("~~~\n{output}\n~~~"),
            format!("    {output}"),
            format!("\\{output}"),
            format!(r#":codex-file-citation{{path="abc" path="{path}"}}"#),
            format!(r#":codex-file-citation{{path="{path}.bak"}}"#),
            format!(r#":codex-file-citation{{label="{path}"}}"#),
            format!(r#"::git-commit{{path="{path}"}}"#),
            output.trim_end_matches('}').to_owned(),
        ] {
            assert!(chunk(root, &text, path, 0).is_err(), "{text}");
        }
        let encoded = path.replace(' ', "%20").replace('#', "%23");
        for url in ["file://", "sandbox:", "codex-file-mention://"] {
            let text = format!("[report]({url}{encoded}#L7)");
            assert_eq!(chunk(root, &text, path, 0).unwrap()["total"], 6);
        }
        assert!(!references(&format!("[x](file://host{encoded})"), path));
    }

    #[test]
    fn file_links_resolve_fragments_without_changing_the_original_bytes() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let bytes = b"\x00\xff\r\n";
        for (name, link) in [
            (
                "linux_fence-array.c",
                "[linux_fence-array.c](linux_fence-array.c#L119)",
            ),
            ("linux_fence.c", "[linux_fence.c](linux_fence.c#L73-L89)"),
            ("Makefile", "[Build](Makefile)"),
            ("a #b(1).bin", "[binary](a%20%23b(1).bin \"Binary\")"),
            ("a#L5", "[data](a%23L5)"),
            ("plan.dat", "[artifact][a]\n\n[a]: plan.dat"),
        ] {
            let file = root.join(name);
            std::fs::write(&file, bytes).unwrap();
            let result = chunk(root, link, name, 0).unwrap();
            assert_eq!(result["data"], STANDARD.encode(bytes));
            assert!(chunk(root, link, "other", 0).is_err());
        }
        assert!(chunk(root, "`[sample](Makefile)`", "Makefile", 0).is_err());
        let source = root.join("linux_fence.c");
        let full = source.to_str().unwrap();
        let table = format!("| [linux_fence.c]({full}#L73) | change |");
        assert_eq!(chunk(root, &table, full, 0).unwrap()["total"], 4);
        assert!(chunk(root, "[x](a%23L5)", "a", 0).is_err());
        assert!(chunk(root, "[x](Makefile.bak#L5)", "Makefile", 0).is_err());
        std::fs::write(root.join(".env"), bytes).unwrap();
        assert!(chunk(root, "[x](.env#L1)", ".env", 0).is_err());
        assert!(chunk(root, "[x](../Makefile#L1)", "../Makefile", 0).is_err());
        assert!(chunk(root, "[x](https://host/Makefile)", "Makefile", 0).is_err());
    }

    #[test]
    fn html_requires_a_referenced_file_in_the_session_directory() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let body = b"<!doctype html><button>Try</button>";
        for name in ["Preview.html", "preview.HTM"] {
            let path = root.join(name);
            std::fs::write(&path, body).unwrap();
            let path = path.to_str().unwrap();
            let text = format!("**[打开可交互设计稿，亲自试一下]({path})**");
            let result = chunk(root, &text, path, 0).unwrap();
            assert_eq!(result["data"], STANDARD.encode(body));
            assert!(chunk(root, "Preview.html", path, 0).is_err());
            assert!(chunk(root, &text, path, body.len() as u64 + 1).is_err());
        }
        let sub = root.join("sub");
        std::fs::create_dir(&sub).unwrap();
        assert!(chunk(&sub, "[x](../Preview.html)", "../Preview.html", 0).is_err());
        #[cfg(unix)]
        {
            std::os::unix::fs::symlink(root.join("Preview.html"), sub.join("link.html")).unwrap();
            assert!(chunk(&sub, "[x](link.html)", "link.html", 0).is_err());
        }
    }

    #[test]
    fn chunks_are_bounded() {
        let dir = tempfile::tempdir().unwrap();
        let file = dir.path().join("test.zip");
        let handle = std::fs::File::create(file).unwrap();
        handle.set_len(CHUNK_SIZE as u64 + 1).unwrap();
        let last = chunk(dir.path(), "[zip](test.zip)", "test.zip", CHUNK_SIZE as u64).unwrap();
        assert_eq!(last["data"], "AA==");
        handle.set_len(MAX_BYTES + 1).unwrap();
        assert!(chunk(dir.path(), "[zip](test.zip)", "test.zip", 0).is_err());
    }
}
