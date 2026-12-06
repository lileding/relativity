use crate::store::SqliteStore;
use crate::workspace::fs::probe_git_repo;
use serde::Serialize;
use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;
use thiserror::Error;
use uuid::Uuid;

#[derive(Debug, Error)]
pub enum WorktreeError {
    #[error("source path is not a git repository: {0}")]
    NotAGitRepo(String),
    #[error("worktree has uncommitted changes")]
    DirtyWorktree { dirty_files: Vec<String> },
    #[error("session not found or has no worktree: {0}")]
    NotFound(String),
    #[error("git command failed: {0}")]
    GitFailed(String),
    #[error("io error: {0}")]
    Io(#[from] std::io::Error),
}

#[derive(Debug, Clone)]
pub struct CreatedWorktree {
    pub worktree_path: PathBuf,
    pub source_repo_path: String,
    pub branch: String,
    pub base_ref: String,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct WorktreeInfo {
    pub session_id: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub workspace_id: Option<String>,
    pub title: String,
    pub worktree_path: String,
    pub exists_on_disk: bool,
    pub source_repo_path: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub branch: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub base_ref: Option<String>,
    pub is_dirty: bool,
    pub dirty_files: Vec<String>,
    pub run_state: String,
}

pub fn create_worktree(
    worktrees_root: &Path,
    source_repo_path: &str,
    base_ref_opt: Option<&str>,
) -> Result<CreatedWorktree, WorktreeError> {
    let repo_dir = Path::new(source_repo_path);
    let (is_git, _) = probe_git_repo(repo_dir);
    if !is_git {
        return Err(WorktreeError::NotAGitRepo(source_repo_path.to_string()));
    }
    let canonical_repo = fs::canonicalize(repo_dir)?;
    let repo_slug = canonical_repo
        .file_name()
        .and_then(|s| s.to_str())
        .map(sanitize_slug)
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| "repo".to_string());

    let short_id = &Uuid::new_v4().simple().to_string()[..8];
    let branch = format!("relativity/{short_id}");
    let base_ref = base_ref_opt
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or("HEAD")
        .to_string();

    let repo_wt_parent = worktrees_root.join(&repo_slug);
    fs::create_dir_all(&repo_wt_parent)?;
    let wt_path = repo_wt_parent.join(short_id);

    let output = Command::new("git")
        .arg("-C")
        .arg(&canonical_repo)
        .args(["worktree", "add", "-b", &branch])
        .arg(&wt_path)
        .arg(&base_ref)
        .output()?;

    if !output.status.success() {
        let stderr = String::from_utf8_lossy(&output.stderr).trim().to_string();
        return Err(WorktreeError::GitFailed(stderr));
    }

    Ok(CreatedWorktree {
        worktree_path: fs::canonicalize(&wt_path).unwrap_or(wt_path),
        source_repo_path: canonical_repo.display().to_string(),
        branch,
        base_ref,
    })
}

pub fn git_dirty_files(path: &Path) -> Vec<String> {
    if !path.is_dir() {
        return Vec::new();
    }
    let Ok(output) = Command::new("git")
        .arg("-C")
        .arg(path)
        .args(["status", "--porcelain"])
        .output()
    else {
        return Vec::new();
    };
    if !output.status.success() {
        return Vec::new();
    }
    String::from_utf8_lossy(&output.stdout)
        .lines()
        .map(|l| l.trim().to_string())
        .filter(|l| !l.is_empty())
        .collect()
}

fn is_managed_worktree_path(path: &Path, worktrees_root: &Path) -> bool {
    let Ok(canon_root) = fs::canonicalize(worktrees_root) else {
        return false;
    };
    let canon_path = fs::canonicalize(path).unwrap_or_else(|_| path.to_path_buf());
    canon_path != canon_root && canon_path.starts_with(&canon_root)
}

pub fn list_worktrees(
    store: &SqliteStore,
    worktrees_root: &Path,
    workspace_id_filter: Option<&str>,
    source_repo_filter: Option<&str>,
) -> Vec<WorktreeInfo> {
    let sessions = store.list_sessions(true).unwrap_or_default();
    let mut out = Vec::new();
    for s in sessions {
        if s.execution_mode != "worktree" {
            continue;
        }
        if let Some(wf) = workspace_id_filter {
            if s.workspace_id.as_deref() != Some(wf) {
                continue;
            }
        }
        if let Some(rf) = source_repo_filter {
            if s.source_repo_path.as_deref() != Some(rf) {
                continue;
            }
        }
        let wt_path = Path::new(&s.cwd);
        if !is_managed_worktree_path(wt_path, worktrees_root) {
            continue;
        }
        let exists_on_disk = wt_path.is_dir();
        if !exists_on_disk && s.closed {
            continue;
        }
        let dirty_files = git_dirty_files(wt_path);
        out.push(WorktreeInfo {
            session_id: s.session_id,
            workspace_id: s.workspace_id,
            title: s.title,
            worktree_path: s.cwd,
            exists_on_disk,
            source_repo_path: s.source_repo_path.unwrap_or_default(),
            branch: s.worktree_branch,
            base_ref: s.worktree_base_ref,
            is_dirty: !dirty_files.is_empty(),
            dirty_files,
            run_state: s.run_state,
        });
    }
    out
}

pub fn cleanup_worktree(
    store: &SqliteStore,
    worktrees_root: &Path,
    session_id: &str,
    delete_branch: bool,
    force: bool,
) -> Result<(), WorktreeError> {
    let session = store
        .get_session(session_id)
        .ok()
        .flatten()
        .ok_or_else(|| WorktreeError::NotFound(session_id.to_string()))?;

    if session.execution_mode != "worktree" {
        return Err(WorktreeError::NotFound(session_id.to_string()));
    }

    let wt_path = Path::new(&session.cwd);
    if !is_managed_worktree_path(wt_path, worktrees_root) {
        return Err(WorktreeError::NotFound(format!(
            "session {session_id} does not own a daemon-managed worktree"
        )));
    }
    if wt_path.is_dir() {
        let dirty = git_dirty_files(wt_path);
        if !dirty.is_empty() && !force {
            return Err(WorktreeError::DirtyWorktree { dirty_files: dirty });
        }
        if let Some(repo) = &session.source_repo_path {
            let mut cmd = Command::new("git");
            cmd.arg("-C").arg(repo).args(["worktree", "remove"]);
            if force {
                cmd.arg("--force");
            }
            cmd.arg(wt_path);
            let output = cmd.output()?;
            if !output.status.success() {
                let stderr = String::from_utf8_lossy(&output.stderr).trim().to_string();
                return Err(WorktreeError::GitFailed(stderr));
            }
        } else {
            fs::remove_dir_all(wt_path)?;
        }
    }

    if delete_branch {
        if let (Some(repo), Some(branch)) = (&session.source_repo_path, &session.worktree_branch) {
            let flag = if force { "-D" } else { "-d" };
            let _ = Command::new("git")
                .arg("-C")
                .arg(repo)
                .args(["branch", flag, branch])
                .output();
        }
    }

    let _ = store.clear_worktree_metadata(session_id);
    Ok(())
}

fn sanitize_slug(s: &str) -> String {
    s.chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || c == '-' || c == '_' {
                c
            } else {
                '-'
            }
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::store::NewSessionRecord;
    use tempfile::tempdir;

    fn init_git_repo(dir: &Path) {
        fs::create_dir_all(dir).unwrap();
        assert!(Command::new("git").arg("-C").arg(dir).arg("init").status().unwrap().success());
        assert!(Command::new("git").arg("-C").arg(dir).args(["config", "user.email", "test@example.com"]).status().unwrap().success());
        assert!(Command::new("git").arg("-C").arg(dir).args(["config", "user.name", "Test"]).status().unwrap().success());
        fs::write(dir.join("README.md"), "# demo\n").unwrap();
        assert!(Command::new("git").arg("-C").arg(dir).args(["add", "."]).status().unwrap().success());
        assert!(Command::new("git").arg("-C").arg(dir).args(["commit", "-m", "init"]).status().unwrap().success());
    }

    #[test]
    fn worktree_create_dirty_block_and_cleanup() {
        let dir = tempdir().unwrap();
        let repo = dir.path().join("myrepo");
        init_git_repo(&repo);

        let wt_root = dir.path().join("worktrees");
        let created = create_worktree(&wt_root, repo.to_str().unwrap(), None).unwrap();
        assert!(created.worktree_path.is_dir());
        assert!(created.branch.starts_with("relativity/"));

        let store = SqliteStore::open(&dir.path().join("state.db")).unwrap();
        store
            .upsert_session(&NewSessionRecord {
                session_id: "sess-wt-1".into(),
                harness_id: "agy".into(),
                session_kind: "workspace".into(),
                workspace_id: Some("ws-1".into()),
                execution_mode: "worktree".into(),
                cwd: created.worktree_path.display().to_string(),
                additional_directories: vec![],
                source_repo_path: Some(created.source_repo_path.clone()),
                worktree_branch: Some(created.branch.clone()),
                worktree_base_ref: Some(created.base_ref.clone()),
                title: "WT Session".into(),
                config_options: None,
                modes: None,
                run_state: "idle".into(),
            })
            .unwrap();

        // Write uncommitted file -> cleanup without force must fail
        fs::write(created.worktree_path.join("dirty.txt"), "uncommitted").unwrap();
        let err = cleanup_worktree(&store, &wt_root, "sess-wt-1", true, false).unwrap_err();
        assert!(matches!(err, WorktreeError::DirtyWorktree { .. }));
        assert!(created.worktree_path.is_dir());

        // Cleanup with force removes worktree
        cleanup_worktree(&store, &wt_root, "sess-wt-1", true, true).unwrap();
        assert!(!created.worktree_path.exists());

        // Cleanup refuses to touch a user-owned repo/worktree outside wt_root.
        store
            .upsert_session(&NewSessionRecord {
                session_id: "sess-wt-user".into(),
                harness_id: "agy".into(),
                session_kind: "workspace".into(),
                workspace_id: Some("ws-1".into()),
                execution_mode: "worktree".into(),
                cwd: repo.display().to_string(),
                additional_directories: vec![],
                source_repo_path: Some(repo.display().to_string()),
                worktree_branch: Some("main".into()),
                worktree_base_ref: None,
                title: "User WT Session".into(),
                config_options: None,
                modes: None,
                run_state: "idle".into(),
            })
            .unwrap();
        let err_user = cleanup_worktree(&store, &wt_root, "sess-wt-user", true, true).unwrap_err();
        assert!(matches!(err_user, WorktreeError::NotFound(_)));
        assert!(repo.is_dir());
    }
}
