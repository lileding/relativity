use serde::Serialize;
use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;
use thiserror::Error;

const MAX_DIFF_BYTES: usize = 512 * 1024;
const MAX_READ_BYTES: usize = 256 * 1024;

#[derive(Debug, Error)]
pub enum WorkspaceFsError {
    #[error("invalid path: {0}")]
    InvalidPath(String),
    #[error("path escapes workspace boundary")]
    PathEscape,
    #[error("io error: {0}")]
    Io(#[from] std::io::Error),
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct DirectoryEntry {
    pub name: String,
    pub path: String,
    pub is_git_repo: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub current_branch: Option<String>,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct BrowseResponse {
    pub current_path: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub parent_path: Option<String>,
    pub is_git_repo: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub current_branch: Option<String>,
    pub roots: Vec<String>,
    pub entries: Vec<DirectoryEntry>,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct GitDiffResponse {
    pub cwd: String,
    pub is_git_repo: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub branch: Option<String>,
    pub status: String,
    pub diff: String,
    pub truncated: bool,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ReadFileResponse {
    pub path: String,
    pub content: String,
    pub total_lines: usize,
    pub start_line: usize,
    pub end_line: usize,
    pub truncated: bool,
}

pub fn probe_git_repo(dir: &Path) -> (bool, Option<String>) {
    if !dir.is_dir() {
        return (false, None);
    }
    let ok = Command::new("git")
        .arg("-C")
        .arg(dir)
        .args(["rev-parse", "--is-inside-work-tree"])
        .output()
        .map(|o| o.status.success() && String::from_utf8_lossy(&o.stdout).trim() == "true")
        .unwrap_or(false);
    if !ok {
        return (false, None);
    }
    let branch = Command::new("git")
        .arg("-C")
        .arg(dir)
        .args(["rev-parse", "--abbrev-ref", "HEAD"])
        .output()
        .ok()
        .filter(|o| o.status.success())
        .map(|o| String::from_utf8_lossy(&o.stdout).trim().to_string())
        .filter(|s| !s.is_empty());
    (true, branch)
}

pub fn browse_directory(
    path_opt: Option<&str>,
    workspace_roots: &[PathBuf],
) -> Result<BrowseResponse, WorkspaceFsError> {
    let target = match path_opt.map(str::trim).filter(|s| !s.is_empty()) {
        Some(p) => PathBuf::from(p),
        None => workspace_roots
            .first()
            .cloned()
            .unwrap_or_else(|| PathBuf::from("/")),
    };

    if !target.is_dir() {
        return Err(WorkspaceFsError::InvalidPath(format!(
            "not a directory: {}",
            target.display()
        )));
    }
    let canonical = fs::canonicalize(&target)?;
    let (is_git_repo, current_branch) = probe_git_repo(&canonical);
    let parent_path = canonical.parent().map(|p| p.display().to_string());

    let mut entries = Vec::new();
    for entry in fs::read_dir(&canonical)? {
        let Ok(entry) = entry else { continue };
        let Ok(ft) = entry.file_type() else { continue };
        if !ft.is_dir() {
            continue;
        }
        let name = entry.file_name().to_string_lossy().to_string();
        if name.starts_with('.') {
            continue;
        }
        let p = entry.path();
        let (sub_git, sub_branch) = probe_git_repo(&p);
        entries.push(DirectoryEntry {
            name,
            path: p.display().to_string(),
            is_git_repo: sub_git,
            current_branch: sub_branch,
        });
    }
    entries.sort_by(|a, b| a.name.to_lowercase().cmp(&b.name.to_lowercase()));

    Ok(BrowseResponse {
        current_path: canonical.display().to_string(),
        parent_path,
        is_git_repo,
        current_branch,
        roots: workspace_roots
            .iter()
            .map(|p| p.display().to_string())
            .collect(),
        entries,
    })
}

pub fn git_diff(cwd: &str) -> Result<GitDiffResponse, WorkspaceFsError> {
    let dir = Path::new(cwd);
    if !dir.is_dir() {
        return Err(WorkspaceFsError::InvalidPath(format!(
            "not a directory: {cwd}"
        )));
    }
    let (is_git_repo, branch) = probe_git_repo(dir);
    if !is_git_repo {
        return Ok(GitDiffResponse {
            cwd: cwd.to_string(),
            is_git_repo: false,
            branch: None,
            status: String::new(),
            diff: String::new(),
            truncated: false,
        });
    }

    let status_out = Command::new("git")
        .arg("-C")
        .arg(dir)
        .args(["status", "--porcelain"])
        .output()?;
    let status = String::from_utf8_lossy(&status_out.stdout).to_string();

    let diff_out = Command::new("git")
        .arg("-C")
        .arg(dir)
        .args(["diff", "HEAD"])
        .output()?;
    let mut diff_bytes = diff_out.stdout;
    if diff_bytes.is_empty() {
        // Fallback when repo has no commits yet
        if let Ok(unstaged) = Command::new("git").arg("-C").arg(dir).args(["diff"]).output() {
            diff_bytes = unstaged.stdout;
        }
    }
    let truncated = diff_bytes.len() > MAX_DIFF_BYTES;
    if truncated {
        diff_bytes.truncate(MAX_DIFF_BYTES);
    }
    let diff = String::from_utf8_lossy(&diff_bytes).to_string();

    Ok(GitDiffResponse {
        cwd: cwd.to_string(),
        is_git_repo: true,
        branch,
        status,
        diff,
        truncated,
    })
}

pub fn read_file(
    cwd: &str,
    rel_or_abs_path: &str,
    start_line: Option<usize>,
    end_line: Option<usize>,
) -> Result<ReadFileResponse, WorkspaceFsError> {
    let root = fs::canonicalize(cwd).map_err(|_| WorkspaceFsError::InvalidPath(cwd.to_string()))?;
    let candidate = {
        let p = Path::new(rel_or_abs_path);
        if p.is_absolute() {
            p.to_path_buf()
        } else {
            root.join(p)
        }
    };
    let canonical = fs::canonicalize(&candidate)
        .map_err(|_| WorkspaceFsError::InvalidPath(rel_or_abs_path.to_string()))?;

    if !canonical.starts_with(&root) {
        return Err(WorkspaceFsError::PathEscape);
    }
    if !canonical.is_file() {
        return Err(WorkspaceFsError::InvalidPath("not a regular file".into()));
    }

    let raw = fs::read_to_string(&canonical)?;
    let lines: Vec<&str> = raw.lines().collect();
    let total_lines = lines.len();
    let start = start_line.unwrap_or(1).max(1);
    let end = end_line.unwrap_or(total_lines).min(total_lines.max(1));

    let mut slice = if start <= end && !lines.is_empty() {
        lines[(start - 1)..end].join("\n")
    } else {
        String::new()
    };

    let mut truncated = false;
    if slice.len() > MAX_READ_BYTES {
        let mut cut = MAX_READ_BYTES;
        while !slice.is_char_boundary(cut) && cut > 0 {
            cut -= 1;
        }
        slice.truncate(cut);
        truncated = true;
    }

    Ok(ReadFileResponse {
        path: canonical.display().to_string(),
        content: slice,
        total_lines,
        start_line: start,
        end_line: end,
        truncated,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use tempfile::tempdir;

    #[test]
    fn read_file_blocks_path_traversal() {
        let dir = tempdir().unwrap();
        let ws = dir.path().join("ws");
        let outside = dir.path().join("secret.txt");
        fs::create_dir_all(&ws).unwrap();
        fs::write(ws.join("hello.txt"), "line1\nline2\nline3\n").unwrap();
        fs::write(&outside, "top-secret").unwrap();

        let ok = read_file(ws.to_str().unwrap(), "hello.txt", Some(2), Some(3)).unwrap();
        assert_eq!(ok.content, "line2\nline3");
        assert_eq!(ok.total_lines, 3);

        let err1 = read_file(ws.to_str().unwrap(), "../secret.txt", None, None);
        assert!(matches!(err1, Err(WorkspaceFsError::PathEscape)));

        let err2 = read_file(ws.to_str().unwrap(), outside.to_str().unwrap(), None, None);
        assert!(matches!(err2, Err(WorkspaceFsError::PathEscape)));
    }
}
