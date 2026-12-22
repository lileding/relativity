use super::{invalid, str_field, Result};
use base64::{engine::general_purpose::STANDARD, Engine};
use serde_json::{json, Value};
use std::{
    io::Write,
    os::unix::fs::{DirBuilderExt, OpenOptionsExt},
    path::{Path, PathBuf},
};

pub(crate) fn upload_root(data: &Path, session: &str) -> Result<PathBuf> {
    if session.is_empty()
        || session.len() > 128
        || !session
            .bytes()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, b'-' | b'_'))
    {
        return Err(invalid("Invalid Codex upload session"));
    }
    Ok(data
        .canonicalize()
        .map_err(storage)?
        .join("codex-uploads")
        .join(session))
}

pub(crate) struct Prepared {
    pub input: Vec<Value>,
    directories: Vec<tempfile::TempDir>,
}

impl Prepared {
    pub fn commit(self) {
        for directory in self.directories {
            drop(directory.keep());
        }
    }
}

fn storage(error: std::io::Error) -> super::Error {
    super::Error::Rpc {
        code: -32603,
        message: format!("Cannot store Codex attachment: {error}"),
        data: None,
    }
}

pub(crate) fn prepare_inputs(blocks: &Value, root: &Path) -> Result<Prepared> {
    let blocks = blocks
        .as_array()
        .filter(|a| !a.is_empty())
        .ok_or_else(|| invalid("Empty prompt"))?;
    let mut prepared = Prepared {
        input: vec![],
        directories: vec![],
    };
    let mut remaining = crate::workspace::attachment::MAX_BYTES as usize;
    for block in blocks {
        let kind = str_field(block, "type")?;
        let value = match kind {
            "text" => json!({"type":"text","text":str_field(block,"text")?,"text_elements":[]}),
            "skill" | "mention" => {
                json!({"type":kind,"name":str_field(block,"name")?,"path":str_field(block,"path")?})
            }
            "image" | "audio" if block["fileId"].is_string() => {
                json!({"type":kind,"fileId":block["fileId"]})
            }
            "image" | "audio" => {
                let mime = str_field(block, "mimeType")?;
                let data = str_field(block, "data")?;
                if !mime.starts_with(&format!("{kind}/"))
                    || mime.contains([',', ';', '\n', '\r'])
                    || data.len() > remaining.div_ceil(3) * 4
                {
                    return Err(invalid("Invalid or oversized media input"));
                }
                let size = STANDARD
                    .decode(data)
                    .map_err(|_| invalid("Invalid media data"))?
                    .len();
                remaining = remaining
                    .checked_sub(size)
                    .ok_or_else(|| invalid("Attachments exceed 16 MiB"))?;
                json!({"type":kind,"url":format!("data:{mime};base64,{data}")})
            }
            "resource" | "localImage" | "localAudio" => {
                // Even local media must arrive as bytes. Never interpret a client path as a host file.
                let resource = &block["resource"];
                let name = str_field(resource, "uri")?
                    .strip_prefix("file:///")
                    .filter(|s| {
                        !s.is_empty()
                            && s.len() <= 255
                            && !s.starts_with('.')
                            && !s.contains(['/', '\\', '<', '>'])
                            && !s.chars().any(char::is_control)
                    })
                    .ok_or_else(|| invalid("Invalid attachment name"))?;
                let blob = str_field(resource, "blob")?;
                if blob.len() > remaining.div_ceil(3) * 4 {
                    return Err(invalid("Attachments exceed 16 MiB"));
                }
                let bytes = STANDARD
                    .decode(blob)
                    .map_err(|_| invalid("Invalid attachment data"))?;
                remaining = remaining
                    .checked_sub(bytes.len())
                    .ok_or_else(|| invalid("Attachments exceed 16 MiB"))?;
                std::fs::DirBuilder::new()
                    .recursive(true)
                    .mode(0o700)
                    .create(root)
                    .map_err(storage)?;
                if !root.is_absolute() || root.canonicalize().map_err(storage)? != root {
                    return Err(invalid("Invalid upload directory"));
                }
                let dir = tempfile::Builder::new()
                    .prefix("file-")
                    .tempdir_in(root)
                    .map_err(storage)?;
                let path = dir.path().join(name);
                let mut file = std::fs::OpenOptions::new()
                    .write(true)
                    .create_new(true)
                    .mode(0o600)
                    .open(&path)
                    .map_err(storage)?;
                file.write_all(&bytes).map_err(storage)?;
                prepared.directories.push(dir);
                match (kind, resource["mimeType"].as_str().unwrap_or_default()) {
                    ("localImage", _) => json!({"type":"localImage","path":path}),
                    ("localAudio", _) => json!({"type":"localAudio","path":path}),
                    (_, mime) if mime.starts_with("audio/") => {
                        json!({"type":"localAudio","path":path})
                    }
                    _ => {
                        let label = name.replace('[', "\\[").replace(']', "\\]");
                        let target = path
                            .to_str()
                            .ok_or_else(|| invalid("Invalid upload path"))?
                            .replace('%', "%25")
                            .replace('#', "%23")
                            .replace('?', "%3F");
                        json!({"type":"text","text":format!("\n[{}](<{}>)\n",label,target),"text_elements":[]})
                    }
                }
            }
            _ => return Err(invalid("Unsupported Codex input")),
        };
        prepared.input.push(value);
    }
    Ok(prepared)
}
