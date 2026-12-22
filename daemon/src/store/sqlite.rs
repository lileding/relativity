mod history;
use chrono::Utc;
use rusqlite::{params, Connection, OptionalExtension};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::path::Path;
use std::sync::{Arc, Mutex};
use thiserror::Error;

#[derive(Debug, Error)]
pub enum StoreError {
    #[error("history spool error: {0}")]
    Replay(#[from] std::io::Error),
    #[error("sqlite error: {0}")]
    Sqlite(#[from] rusqlite::Error),
    #[error("json error: {0}")]
    Json(#[from] serde_json::Error),
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WorkspaceRecordRow {
    pub id: String,
    pub host_id: String,
    pub display_name: String,
    pub directories: Value,
    pub accent_color: String,
    pub icon: String,
    pub pinned: bool,
    pub sort_order: i64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub default_execution_mode: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub default_harness_id: Option<String>,
    pub updated_at: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub deleted_at: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SessionSummary {
    pub session_id: String,
    pub harness_id: String,
    pub session_kind: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub workspace_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub project_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub project_name: Option<String>,
    #[serde(default)]
    pub read_only: bool,
    pub execution_mode: String,
    pub cwd: String,
    #[serde(default)]
    pub additional_directories: Vec<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub source_repo_path: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub worktree_branch: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub worktree_base_ref: Option<String>,
    pub title: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub config_options: Option<Value>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub modes: Option<Value>,
    pub run_state: String,
    pub latest_seq: u64,
    pub closed: bool,
    pub pending_approval_count: usize,
    pub created_at: String,
    pub updated_at: String,
}

#[derive(Debug, Clone)]
pub struct NewSessionRecord {
    pub session_id: String,
    pub harness_id: String,
    pub session_kind: String,
    pub workspace_id: Option<String>,
    pub execution_mode: String,
    pub cwd: String,
    pub additional_directories: Vec<String>,
    pub source_repo_path: Option<String>,
    pub worktree_branch: Option<String>,
    pub worktree_base_ref: Option<String>,
    pub title: String,
    pub config_options: Option<Value>,
    pub modes: Option<Value>,
    pub run_state: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct EventRecord {
    pub session_id: String,
    pub seq: u64,
    pub ts: String,
    pub method: String,
    pub payload: Value,
}

#[derive(Debug, Clone)]
pub enum EventReplay {
    Events {
        events: Vec<EventRecord>,
        latest_seq: u64,
    },
    ResyncRequired {
        latest_seq: u64,
    },
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ApprovalRecord {
    pub approval_id: String,
    pub session_id: String,
    pub upstream_rpc_id: Value,
    pub tool_name: String,
    pub tool_call: Value,
    pub options: Value,
    pub status: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub resolved_option_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub resolved_by: Option<String>,
    pub created_at: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub resolved_at: Option<String>,
}

#[derive(Debug, Clone)]
pub enum ApprovalResolutionOutcome {
    Resolved(ApprovalRecord),
    AlreadyResolved,
    NotFound,
}

#[derive(Clone)]
pub struct SqliteStore {
    conn: Arc<Mutex<Connection>>,
}

impl SqliteStore {
    pub fn open(path: &Path) -> Result<Self, StoreError> {
        if let Some(parent) = path.parent() {
            let _ = std::fs::create_dir_all(parent);
        }
        let mut conn = Connection::open(path)?;
        conn.execute_batch(
            r#"
            PRAGMA foreign_keys = ON;
            PRAGMA journal_mode = WAL;
            PRAGMA synchronous = NORMAL;

            CREATE TABLE IF NOT EXISTS sessions (
                session_id TEXT PRIMARY KEY,
                harness_id TEXT NOT NULL DEFAULT 'agy',
                session_kind TEXT NOT NULL DEFAULT 'workspace',
                workspace_id TEXT,
                execution_mode TEXT NOT NULL DEFAULT 'local',
                cwd TEXT NOT NULL,
                additional_directories_json TEXT,
                source_repo_path TEXT,
                worktree_branch TEXT,
                worktree_base_ref TEXT,
                title TEXT NOT NULL DEFAULT 'New Conversation',
                user_title TEXT,
                config_options_json TEXT,
                modes_json TEXT,
                run_state TEXT NOT NULL DEFAULT 'idle',
                latest_seq INTEGER NOT NULL DEFAULT 0,
                closed INTEGER NOT NULL DEFAULT 0,
                created_at TEXT NOT NULL,
                updated_at TEXT NOT NULL
            );

            CREATE INDEX IF NOT EXISTS idx_sessions_updated ON sessions(updated_at DESC);

            CREATE TABLE IF NOT EXISTS session_events (
                session_id TEXT NOT NULL,
                seq INTEGER NOT NULL,
                ts TEXT NOT NULL,
                method TEXT NOT NULL,
                payload_json TEXT NOT NULL,
                PRIMARY KEY (session_id, seq)
            );

            CREATE TABLE IF NOT EXISTS pending_approvals (
                approval_id TEXT PRIMARY KEY,
                session_id TEXT NOT NULL,
                upstream_rpc_id_json TEXT NOT NULL,
                tool_name TEXT NOT NULL,
                tool_call_json TEXT NOT NULL,
                options_json TEXT NOT NULL,
                status TEXT NOT NULL DEFAULT 'pending',
                resolved_option_id TEXT,
                resolved_by TEXT,
                created_at TEXT NOT NULL,
                resolved_at TEXT
            );

            CREATE INDEX IF NOT EXISTS idx_approvals_pending ON pending_approvals(status, session_id);

            CREATE TABLE IF NOT EXISTS deleted_sessions (
                session_id TEXT PRIMARY KEY,
                deleted_at TEXT NOT NULL
            );

            CREATE TABLE IF NOT EXISTS workspaces (
                id TEXT PRIMARY KEY,
                display_name TEXT NOT NULL,
                directories_json TEXT NOT NULL,
                accent_color TEXT NOT NULL DEFAULT 'blue',
                icon TEXT NOT NULL DEFAULT 'folder.fill',
                pinned INTEGER NOT NULL DEFAULT 0,
                sort_order INTEGER NOT NULL DEFAULT 0,
                default_execution_mode TEXT,
                default_harness_id TEXT,
                updated_at TEXT NOT NULL,
                deleted_at TEXT
            );
            "#,
        )?;
        let columns = conn
            .prepare("PRAGMA table_info(sessions)")?
            .query_map([], |row| row.get::<_, String>(1))?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        for field in ["user_title", "project_id", "project_name"] {
            if !columns.iter().any(|name| name == field) {
                conn.execute(&format!("ALTER TABLE sessions ADD COLUMN {field} TEXT"), [])?;
            }
        }
        history::initialize(&mut conn)?;
        Ok(Self {
            conn: Arc::new(Mutex::new(conn)),
        })
    }

    pub fn reset_running_on_startup(&self) -> Result<(), StoreError> {
        let now = now_rfc3339();
        let conn = self.conn.lock().unwrap();
        conn.execute(
            "UPDATE sessions SET run_state = 'idle', updated_at = ?1 WHERE run_state IN ('running', 'waitingApproval')",
            params![now],
        )?;
        conn.execute(
            "UPDATE pending_approvals SET status = 'canceled', resolved_at = ?1 WHERE status = 'pending'",
            params![now],
        )?;
        Ok(())
    }

    pub fn upsert_session(&self, rec: &NewSessionRecord) -> Result<SessionSummary, StoreError> {
        let now = now_rfc3339();
        let add_dirs_json = serde_json::to_string(&rec.additional_directories)?;
        let cfg_json = rec
            .config_options
            .as_ref()
            .map(serde_json::to_string)
            .transpose()?;
        let modes_json = rec.modes.as_ref().map(serde_json::to_string).transpose()?;

        let conn = self.conn.lock().unwrap();
        conn.execute(
            r#"
            INSERT INTO sessions (
                session_id, harness_id, session_kind, workspace_id, execution_mode,
                cwd, additional_directories_json, source_repo_path, worktree_branch, worktree_base_ref,
                title, config_options_json, modes_json, run_state, latest_seq, closed, created_at, updated_at
            ) VALUES (
                ?1, ?2, ?3, ?4, ?5,
                ?6, ?7, ?8, ?9, ?10,
                ?11, ?12, ?13, ?14,
                MAX(COALESCE((SELECT MAX(seq) FROM session_events WHERE session_id = ?1), 0),
                    COALESCE((SELECT reset FROM history_state WHERE session = ?1), 0)),
                0, ?15, ?15
            )
            ON CONFLICT(session_id) DO UPDATE SET
                harness_id = excluded.harness_id,
                session_kind = COALESCE(sessions.session_kind, excluded.session_kind),
                workspace_id = COALESCE(sessions.workspace_id, excluded.workspace_id),
                execution_mode = COALESCE(sessions.execution_mode, excluded.execution_mode),
                cwd = excluded.cwd,
                additional_directories_json = COALESCE(excluded.additional_directories_json, sessions.additional_directories_json),
                source_repo_path = COALESCE(sessions.source_repo_path, excluded.source_repo_path),
                worktree_branch = COALESCE(sessions.worktree_branch, excluded.worktree_branch),
                worktree_base_ref = COALESCE(sessions.worktree_base_ref, excluded.worktree_base_ref),
                title = CASE WHEN sessions.title = 'New Conversation' THEN excluded.title ELSE sessions.title END,
                config_options_json = COALESCE(excluded.config_options_json, sessions.config_options_json),
                modes_json = COALESCE(excluded.modes_json, sessions.modes_json),
                closed = 0,
                updated_at = excluded.updated_at
            "#,
            params![
                rec.session_id,
                rec.harness_id,
                rec.session_kind,
                rec.workspace_id,
                rec.execution_mode,
                rec.cwd,
                add_dirs_json,
                rec.source_repo_path,
                rec.worktree_branch,
                rec.worktree_base_ref,
                rec.title,
                cfg_json,
                modes_json,
                rec.run_state,
                now
            ],
        )?;
        drop(conn);
        Ok(self.get_session(&rec.session_id)?.expect("upserted session must exist"))
    }

    /// Import new sessions. Codex also owns the shared title across clients.
    pub fn sync_discovered_session(
        &self,
        session_id: &str,
        harness_id: &str,
        cwd: &str,
        title: Option<&str>,
        updated_at: Option<&str>,
    ) -> Result<bool, StoreError> {
        let now = now_rfc3339();
        let ts = updated_at.unwrap_or(&now);
        let title_str = title
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or("New Conversation");
        let conn = self.conn.lock().unwrap();
        let deleted: i64 = conn.query_row(
            "SELECT EXISTS(SELECT 1 FROM deleted_sessions WHERE session_id = ?1)",
            params![session_id],
            |r| r.get(0),
        )?;
        if deleted != 0 {
            return Ok(false);
        }
        let rows = conn.execute(
            r#"
            INSERT OR IGNORE INTO sessions (
                session_id, harness_id, session_kind, execution_mode, cwd,
                title, run_state, latest_seq, closed, created_at, updated_at
            ) VALUES (?1, ?2, 'workspace', CASE WHEN ?2='claude' THEN 'external' ELSE 'local' END, ?3, ?4, 'idle', 0, 0, ?5, ?5)
            ON CONFLICT(session_id) DO UPDATE SET
                title = excluded.title, user_title = NULL,
                updated_at = MAX(sessions.updated_at, excluded.updated_at)
            WHERE sessions.harness_id = 'codex' AND excluded.harness_id = 'codex'
              AND (sessions.title IS NOT excluded.title OR sessions.user_title IS NOT NULL)
              AND ?6 IS NOT NULL
            "#,
            params![
                session_id,
                harness_id,
                cwd,
                title_str,
                ts,
                title.filter(|s| !s.trim().is_empty())
            ],
        )?;
        Ok(rows > 0)
    }

    pub(crate) fn sync_project(
        &self,
        session: &str,
        harness: &str,
        item: &Value,
    ) -> Result<bool, StoreError> {
        let project = item["projectId"].as_str().filter(|s| !s.is_empty());
        let name = project
            .and_then(|_| item["projectName"].as_str())
            .filter(|s| !s.trim().is_empty());
        let conn = self.conn.lock().unwrap();
        Ok(conn.execute(
            "UPDATE sessions SET project_id=?1, project_name=?2
            WHERE session_id=?3 AND harness_id=?4 AND (project_id IS NOT ?1 OR project_name IS NOT ?2)",
            params![project, name, session, harness],
        )? > 0)
    }

    pub fn is_session_deleted(&self, session_id: &str) -> Result<bool, StoreError> {
        let conn = self.conn.lock().unwrap();
        let deleted: i64 = conn.query_row(
            "SELECT EXISTS(SELECT 1 FROM deleted_sessions WHERE session_id = ?1)",
            params![session_id],
            |r| r.get(0),
        )?;
        Ok(deleted != 0)
    }

    pub fn rename_session(
        &self,
        session_id: &str,
        user_title: &str,
    ) -> Result<Option<SessionSummary>, StoreError> {
        let now = now_rfc3339();
        {
            let conn = self.conn.lock().unwrap();
            let deleted: i64 = conn.query_row(
                "SELECT EXISTS(SELECT 1 FROM deleted_sessions WHERE session_id = ?1)",
                params![session_id],
                |r| r.get(0),
            )?;
            if deleted != 0 {
                return Ok(None);
            }
            let updated = conn.execute(
                "UPDATE sessions SET
                    user_title = CASE WHEN harness_id = 'codex' THEN NULL ELSE ?1 END,
                    title = CASE WHEN harness_id = 'codex' THEN ?1 ELSE title END,
                    updated_at = ?2 WHERE session_id = ?3",
                params![user_title, now, session_id],
            )?;
            if updated == 0 {
                return Ok(None);
            }
        }
        self.get_session(session_id)
    }

    pub fn delete_session(&self, session_id: &str) -> Result<bool, StoreError> {
        let now = now_rfc3339();
        let mut conn = self.conn.lock().unwrap();
        let tx = conn.transaction()?;
        tx.execute(
            "DELETE FROM pending_approvals WHERE session_id = ?1",
            params![session_id],
        )?;
        tx.execute("DELETE FROM messages WHERE session = ?", [session_id])?;
        tx.execute("DELETE FROM history_state WHERE session = ?", [session_id])?;
        tx.execute(
            "DELETE FROM session_events WHERE session_id = ?1",
            params![session_id],
        )?;
        let removed = tx.execute(
            "DELETE FROM sessions WHERE session_id = ?1",
            params![session_id],
        )?;
        tx.execute(
            "INSERT OR REPLACE INTO deleted_sessions (session_id, deleted_at) VALUES (?1, ?2)",
            params![session_id, now],
        )?;
        tx.commit()?;
        Ok(removed > 0)
    }

    pub fn get_session(&self, session_id: &str) -> Result<Option<SessionSummary>, StoreError> {
        let conn = self.conn.lock().unwrap();
        let mut stmt = conn.prepare(
            r#"
            SELECT
                s.session_id, s.harness_id, s.session_kind, s.workspace_id, s.execution_mode,
                s.cwd, s.additional_directories_json, s.source_repo_path, s.worktree_branch, s.worktree_base_ref,
                COALESCE(s.user_title, s.title), s.config_options_json, s.modes_json, s.run_state, s.latest_seq, s.closed,
                s.created_at, s.updated_at,
                (SELECT COUNT(*) FROM pending_approvals p WHERE p.session_id = s.session_id AND p.status = 'pending'),
                s.project_id, s.project_name
            FROM sessions s
            WHERE s.session_id = ?1
            "#,
        )?;
        let row = stmt.query_row(params![session_id], map_session_row).optional()?;
        Ok(row)
    }

    pub fn list_sessions(&self, include_closed: bool) -> Result<Vec<SessionSummary>, StoreError> {
        let conn = self.conn.lock().unwrap();
        let sql = if include_closed {
            r#"
            SELECT
                s.session_id, s.harness_id, s.session_kind, s.workspace_id, s.execution_mode,
                s.cwd, s.additional_directories_json, s.source_repo_path, s.worktree_branch, s.worktree_base_ref,
                COALESCE(s.user_title, s.title), s.config_options_json, s.modes_json, s.run_state, s.latest_seq, s.closed,
                s.created_at, s.updated_at,
                (SELECT COUNT(*) FROM pending_approvals p WHERE p.session_id = s.session_id AND p.status = 'pending'),
                s.project_id, s.project_name
            FROM sessions s
            ORDER BY s.updated_at DESC
            "#
        } else {
            r#"
            SELECT
                s.session_id, s.harness_id, s.session_kind, s.workspace_id, s.execution_mode,
                s.cwd, s.additional_directories_json, s.source_repo_path, s.worktree_branch, s.worktree_base_ref,
                COALESCE(s.user_title, s.title), s.config_options_json, s.modes_json, s.run_state, s.latest_seq, s.closed,
                s.created_at, s.updated_at,
                (SELECT COUNT(*) FROM pending_approvals p WHERE p.session_id = s.session_id AND p.status = 'pending'),
                s.project_id, s.project_name
            FROM sessions s
            WHERE s.closed = 0
            ORDER BY s.updated_at DESC
            "#
        };
        let mut stmt = conn.prepare(sql)?;
        let rows = stmt.query_map([], map_session_row)?;
        let mut out = Vec::new();
        for r in rows {
            out.push(r?);
        }
        Ok(out)
    }

    pub fn update_session_run_state(
        &self,
        session_id: &str,
        run_state: &str,
    ) -> Result<(), StoreError> {
        let now = now_rfc3339();
        let conn = self.conn.lock().unwrap();
        conn.execute(
            "UPDATE sessions SET run_state = ?1, updated_at = ?2 WHERE session_id = ?3",
            params![run_state, now, session_id],
        )?;
        Ok(())
    }

    pub fn update_session_title(&self, session_id: &str, title: &str) -> Result<(), StoreError> {
        let now = now_rfc3339();
        let conn = self.conn.lock().unwrap();
        conn.execute(
            "UPDATE sessions SET title = ?1, updated_at = ?2 WHERE session_id = ?3",
            params![title, now, session_id],
        )?;
        Ok(())
    }

    pub fn update_session_config(
        &self,
        session_id: &str,
        config_options: Option<&Value>,
        modes: Option<&Value>,
    ) -> Result<(), StoreError> {
        let now = now_rfc3339();
        let cfg_json = config_options.map(serde_json::to_string).transpose()?;
        let modes_json = modes.map(serde_json::to_string).transpose()?;
        let conn = self.conn.lock().unwrap();
        conn.execute(
            r#"
            UPDATE sessions
            SET config_options_json = COALESCE(?1, config_options_json),
                modes_json = COALESCE(?2, modes_json),
                updated_at = ?3
            WHERE session_id = ?4
            "#,
            params![cfg_json, modes_json, now, session_id],
        )?;
        Ok(())
    }

    pub(crate) fn reopen_session(&self, session_id: &str) -> Result<(), StoreError> {
        self.conn.lock().unwrap().execute(
            "UPDATE sessions SET closed = 0 WHERE session_id = ?1",
            [session_id],
        )?;
        Ok(())
    }

    pub fn mark_session_closed(&self, session_id: &str) -> Result<(), StoreError> {
        let now = now_rfc3339();
        let conn = self.conn.lock().unwrap();
        conn.execute(
            "UPDATE sessions SET closed = 1, run_state = 'idle', updated_at = ?1 WHERE session_id = ?2",
            params![now, session_id],
        )?;
        Ok(())
    }

    pub fn clear_worktree_metadata(&self, session_id: &str) -> Result<(), StoreError> {
        let now = now_rfc3339();
        let conn = self.conn.lock().unwrap();
        conn.execute(
            "UPDATE sessions SET closed = 1, updated_at = ?1 WHERE session_id = ?2",
            params![now, session_id],
        )?;
        Ok(())
    }

    pub fn append_event(
        &self,
        session_id: &str,
        method: &str,
        payload: &Value,
        max_events: usize,
    ) -> Result<(u64, String), StoreError> {
        let ts = now_rfc3339();
        let mut conn = self.conn.lock().unwrap();
        let tx = conn.transaction()?;

        let session_seq: i64 = tx
            .query_row(
                "SELECT latest_seq FROM sessions WHERE session_id = ?1",
                params![session_id],
                |row| row.get(0),
            )
            .optional()?
            .unwrap_or(0);
        let max_event_seq: i64 = tx
            .query_row(
                "SELECT COALESCE(MAX(seq), 0) FROM session_events WHERE session_id = ?1",
                params![session_id],
                |row| row.get(0),
            )
            .optional()?
            .unwrap_or(0);
        let next_seq = session_seq.max(max_event_seq) + 1;

        let mut enriched = payload.clone();
        crate::workspace::attachment::strip_input_data(&mut enriched);
        if let Some(obj) = enriched.as_object_mut() {
            let meta = obj
                .entry("_meta".to_string())
                .or_insert_with(|| Value::Object(serde_json::Map::new()));
            if let Some(meta_obj) = meta.as_object_mut() {
                meta_obj.insert("relativitySeq".to_string(), Value::from(next_seq as u64));
                meta_obj.insert("ts".to_string(), Value::from(ts.clone()));
            }
        }
        let payload_json = serde_json::to_string(&enriched)?;

        tx.execute(
            "INSERT INTO session_events (session_id, seq, ts, method, payload_json) VALUES (?1, ?2, ?3, ?4, ?5)",
            params![session_id, next_seq, ts, method, payload_json],
        )?;
        tx.execute(
            "UPDATE sessions SET latest_seq = ?1, updated_at = ?2 WHERE session_id = ?3",
            params![next_seq, ts, session_id],
        )?;

        tx.execute(
            "INSERT OR IGNORE INTO history_state(session) VALUES (?)",
            [session_id],
        )?;
        history::record(&tx, session_id, next_seq, &ts, &payload["update"])?;
        if max_events > 0 {
            let cutoff = next_seq - (max_events as i64);
            if cutoff > 0 {
                tx.execute(
                    "DELETE FROM session_events WHERE session_id = ?1 AND seq <= ?2",
                    params![session_id, cutoff],
                )?;
            }
        }

        tx.commit()?;
        Ok((next_seq as u64, ts))
    }

    pub fn events_after(&self, session_id: &str, after_seq: u64) -> Result<EventReplay, StoreError> {
        let conn = self.conn.lock().unwrap();
        let latest_seq: u64 = conn
            .query_row(
                "SELECT latest_seq FROM sessions WHERE session_id = ?1",
                params![session_id],
                |row| row.get::<_, i64>(0),
            )
            .optional()?
            .unwrap_or(0)
            .max(0) as u64;

        let min_seq: Option<u64> = conn
            .query_row(
                "SELECT MIN(seq) FROM session_events WHERE session_id = ?1",
                params![session_id],
                |row| row.get::<_, Option<i64>>(0),
            )
            .optional()?
            .flatten()
            .map(|v| v.max(0) as u64);

        if latest_seq > after_seq {
            if let Some(min_s) = min_seq {
                if after_seq > 0 && min_s > after_seq + 1 {
                    return Ok(EventReplay::ResyncRequired { latest_seq });
                }
            } else if after_seq > 0 {
                return Ok(EventReplay::ResyncRequired { latest_seq });
            }
        }

        let mut stmt = conn.prepare(
            "SELECT session_id, seq, ts, method, payload_json FROM session_events WHERE session_id = ?1 AND seq > ?2 ORDER BY seq ASC",
        )?;
        let rows = stmt.query_map(params![session_id, after_seq as i64], |row| {
            let payload_str: String = row.get(4)?;
            let payload: Value =
                serde_json::from_str(&payload_str).unwrap_or(Value::Null);
            Ok(EventRecord {
                session_id: row.get(0)?,
                seq: row.get::<_, i64>(1)? as u64,
                ts: row.get(2)?,
                method: row.get(3)?,
                payload,
            })
        })?;
        let mut events = Vec::new();
        for r in rows {
            events.push(r?);
        }
        Ok(EventReplay::Events { events, latest_seq })
    }

    pub fn insert_pending_approval(
        &self,
        approval_id: &str,
        session_id: &str,
        upstream_rpc_id: &Value,
        tool_name: &str,
        tool_call: &Value,
        options: &Value,
    ) -> Result<ApprovalRecord, StoreError> {
        let now = now_rfc3339();
        let rpc_id_json = serde_json::to_string(upstream_rpc_id)?;
        let tool_call_json = serde_json::to_string(tool_call)?;
        let options_json = serde_json::to_string(options)?;
        let conn = self.conn.lock().unwrap();
        conn.execute(
            r#"
            INSERT INTO pending_approvals (
                approval_id, session_id, upstream_rpc_id_json, tool_name, tool_call_json, options_json, status, created_at
            ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, 'pending', ?7)
            "#,
            params![
                approval_id,
                session_id,
                rpc_id_json,
                tool_name,
                tool_call_json,
                options_json,
                now
            ],
        )?;
        drop(conn);
        Ok(ApprovalRecord {
            approval_id: approval_id.to_string(),
            session_id: session_id.to_string(),
            upstream_rpc_id: upstream_rpc_id.clone(),
            tool_name: tool_name.to_string(),
            tool_call: tool_call.clone(),
            options: options.clone(),
            status: "pending".to_string(),
            resolved_option_id: None,
            resolved_by: None,
            created_at: now,
            resolved_at: None,
        })
    }

    pub fn list_pending_approvals(
        &self,
        session_id: Option<&str>,
    ) -> Result<Vec<ApprovalRecord>, StoreError> {
        let conn = self.conn.lock().unwrap();
        let mut out = Vec::new();
        if let Some(sid) = session_id {
            let mut stmt = conn.prepare(
                r#"
                SELECT approval_id, session_id, upstream_rpc_id_json, tool_name, tool_call_json, options_json,
                       status, resolved_option_id, resolved_by, created_at, resolved_at
                FROM pending_approvals
                WHERE status = 'pending' AND session_id = ?1
                ORDER BY created_at ASC
                "#,
            )?;
            let rows = stmt.query_map(params![sid], map_approval_row)?;
            for r in rows {
                out.push(r?);
            }
        } else {
            let mut stmt = conn.prepare(
                r#"
                SELECT approval_id, session_id, upstream_rpc_id_json, tool_name, tool_call_json, options_json,
                       status, resolved_option_id, resolved_by, created_at, resolved_at
                FROM pending_approvals
                WHERE status = 'pending'
                ORDER BY created_at ASC
                "#,
            )?;
            let rows = stmt.query_map([], map_approval_row)?;
            for r in rows {
                out.push(r?);
            }
        }
        Ok(out)
    }

    pub fn resolve_approval_cas(
        &self,
        approval_id: &str,
        option_id: &str,
        resolved_by: &str,
    ) -> Result<ApprovalResolutionOutcome, StoreError> {
        let now = now_rfc3339();
        let conn = self.conn.lock().unwrap();
        let changed = conn.execute(
            r#"
            UPDATE pending_approvals
            SET status = 'resolved', resolved_option_id = ?1, resolved_by = ?2, resolved_at = ?3
            WHERE approval_id = ?4 AND status = 'pending'
            "#,
            params![option_id, resolved_by, now, approval_id],
        )?;

        if changed == 1 {
            let mut stmt = conn.prepare(
                r#"
                SELECT approval_id, session_id, upstream_rpc_id_json, tool_name, tool_call_json, options_json,
                       status, resolved_option_id, resolved_by, created_at, resolved_at
                FROM pending_approvals WHERE approval_id = ?1
                "#,
            )?;
            let rec = stmt.query_row(params![approval_id], map_approval_row)?;
            return Ok(ApprovalResolutionOutcome::Resolved(rec));
        }

        let exists: Option<String> = conn
            .query_row(
                "SELECT status FROM pending_approvals WHERE approval_id = ?1",
                params![approval_id],
                |row| row.get(0),
            )
            .optional()?;
        match exists {
            Some(_) => Ok(ApprovalResolutionOutcome::AlreadyResolved),
            None => Ok(ApprovalResolutionOutcome::NotFound),
        }
    }

    pub fn cancel_session_approvals(&self, session_id: &str) -> Result<Vec<ApprovalRecord>, StoreError> {
        let now = now_rfc3339();
        let conn = self.conn.lock().unwrap();
        let mut stmt = conn.prepare(
            r#"
            SELECT approval_id, session_id, upstream_rpc_id_json, tool_name, tool_call_json, options_json,
                   status, resolved_option_id, resolved_by, created_at, resolved_at
            FROM pending_approvals
            WHERE session_id = ?1 AND status = 'pending'
            "#,
        )?;
        let rows = stmt.query_map(params![session_id], map_approval_row)?;
        let mut pending = Vec::new();
        for r in rows {
            pending.push(r?);
        }
        drop(stmt);

        conn.execute(
            "UPDATE pending_approvals SET status = 'canceled', resolved_at = ?1 WHERE session_id = ?2 AND status = 'pending'",
            params![now, session_id],
        )?;
        Ok(pending)
    }

    pub fn list_workspaces(&self, host_id: &str) -> Result<Vec<WorkspaceRecordRow>, StoreError> {
        let conn = self.conn.lock().unwrap();
        let mut stmt = conn.prepare(
            r#"
            SELECT id, display_name, directories_json, accent_color, icon, pinned, sort_order,
                   default_execution_mode, default_harness_id, updated_at, deleted_at
            FROM workspaces
            WHERE deleted_at IS NULL
            ORDER BY sort_order ASC, updated_at DESC
            "#,
        )?;
        let rows = stmt.query_map([], |row| map_workspace_row(row, host_id))?;
        let mut out = Vec::new();
        for r in rows {
            out.push(r?);
        }
        Ok(out)
    }

    pub fn upsert_workspace(
        &self,
        host_id: &str,
        rec: &WorkspaceRecordRow,
    ) -> Result<WorkspaceRecordRow, StoreError> {
        let now = now_rfc3339();
        let dirs_json = serde_json::to_string(&rec.directories)?;
        let conn = self.conn.lock().unwrap();
        conn.execute(
            r#"
            INSERT INTO workspaces (
                id, display_name, directories_json, accent_color, icon, pinned, sort_order,
                default_execution_mode, default_harness_id, updated_at, deleted_at
            ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, NULL)
            ON CONFLICT(id) DO UPDATE SET
                display_name = excluded.display_name,
                directories_json = excluded.directories_json,
                accent_color = excluded.accent_color,
                icon = excluded.icon,
                pinned = excluded.pinned,
                sort_order = excluded.sort_order,
                default_execution_mode = excluded.default_execution_mode,
                default_harness_id = excluded.default_harness_id,
                updated_at = excluded.updated_at,
                deleted_at = NULL
            "#,
            params![
                rec.id,
                rec.display_name,
                dirs_json,
                rec.accent_color,
                rec.icon,
                if rec.pinned { 1 } else { 0 },
                rec.sort_order,
                rec.default_execution_mode,
                rec.default_harness_id,
                now,
            ],
        )?;
        let mut stmt = conn.prepare(
            r#"
            SELECT id, display_name, directories_json, accent_color, icon, pinned, sort_order,
                   default_execution_mode, default_harness_id, updated_at, deleted_at
            FROM workspaces
            WHERE id = ?1
            "#,
        )?;
        let saved = stmt.query_row(params![rec.id], |row| map_workspace_row(row, host_id))?;
        Ok(saved)
    }

    pub fn delete_workspace(&self, workspace_id: &str) -> Result<bool, StoreError> {
        let now = now_rfc3339();
        let conn = self.conn.lock().unwrap();
        let changed = conn.execute(
            "UPDATE workspaces SET deleted_at = ?1, updated_at = ?1 WHERE id = ?2 AND deleted_at IS NULL",
            params![now, workspace_id],
        )?;
        Ok(changed > 0)
    }
}

fn map_session_row(row: &rusqlite::Row<'_>) -> rusqlite::Result<SessionSummary> {
    let add_dirs_json: Option<String> = row.get(6)?;
    let additional_directories: Vec<String> = add_dirs_json
        .and_then(|s| serde_json::from_str(&s).ok())
        .unwrap_or_default();
    let cfg_json: Option<String> = row.get(11)?;
    let config_options: Option<Value> = cfg_json.and_then(|s| serde_json::from_str(&s).ok());
    let modes_json: Option<String> = row.get(12)?;
    let modes: Option<Value> = modes_json.and_then(|s| serde_json::from_str(&s).ok());

    let execution_mode: String = row.get(4)?;
    let read_only = execution_mode == "external";
    Ok(SessionSummary {
        session_id: row.get(0)?,
        harness_id: row.get(1)?,
        session_kind: row.get(2)?,
        workspace_id: row.get(3)?,
        read_only,
        execution_mode: if read_only {
            "local".into()
        } else {
            execution_mode
        },
        cwd: row.get(5)?,
        additional_directories,
        source_repo_path: row.get(7)?,
        worktree_branch: row.get(8)?,
        worktree_base_ref: row.get(9)?,
        title: row.get(10)?,
        config_options,
        modes,
        run_state: row.get(13)?,
        latest_seq: row.get::<_, i64>(14)?.max(0) as u64,
        closed: row.get::<_, i64>(15)? != 0,
        created_at: row.get(16)?,
        updated_at: row.get(17)?,
        pending_approval_count: row.get::<_, i64>(18)?.max(0) as usize,
        project_id: row.get(19)?,
        project_name: row.get(20)?,
    })
}

fn map_approval_row(row: &rusqlite::Row<'_>) -> rusqlite::Result<ApprovalRecord> {
    let rpc_str: String = row.get(2)?;
    let tc_str: String = row.get(4)?;
    let opt_str: String = row.get(5)?;
    Ok(ApprovalRecord {
        approval_id: row.get(0)?,
        session_id: row.get(1)?,
        upstream_rpc_id: serde_json::from_str(&rpc_str).unwrap_or(Value::Null),
        tool_name: row.get(3)?,
        tool_call: serde_json::from_str(&tc_str).unwrap_or(Value::Null),
        options: serde_json::from_str(&opt_str).unwrap_or(Value::Null),
        status: row.get(6)?,
        resolved_option_id: row.get(7)?,
        resolved_by: row.get(8)?,
        created_at: row.get(9)?,
        resolved_at: row.get(10)?,
    })
}

fn map_workspace_row(row: &rusqlite::Row<'_>, host_id: &str) -> rusqlite::Result<WorkspaceRecordRow> {
    let dirs_json: String = row.get(2)?;
    let directories: Value =
        serde_json::from_str(&dirs_json).unwrap_or_else(|_| Value::Array(Vec::new()));
    Ok(WorkspaceRecordRow {
        id: row.get(0)?,
        host_id: host_id.to_string(),
        display_name: row.get(1)?,
        directories,
        accent_color: row.get(3)?,
        icon: row.get(4)?,
        pinned: row.get::<_, i64>(5)? != 0,
        sort_order: row.get(6)?,
        default_execution_mode: row.get(7)?,
        default_harness_id: row.get(8)?,
        updated_at: row.get(9)?,
        deleted_at: row.get(10)?,
    })
}

pub fn now_rfc3339() -> String {
    Utc::now().to_rfc3339_opts(chrono::SecondsFormat::Secs, true)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    use tempfile::tempdir;

    fn sample_session(id: &str) -> NewSessionRecord {
        NewSessionRecord {
            session_id: id.to_string(),
            harness_id: "agy".to_string(),
            session_kind: "workspace".to_string(),
            workspace_id: Some("ws-1".to_string()),
            execution_mode: "local".to_string(),
            cwd: "/tmp/proj".to_string(),
            additional_directories: vec!["/tmp/lib".to_string()],
            source_repo_path: None,
            worktree_branch: None,
            worktree_base_ref: None,
            title: "Test Session".to_string(),
            config_options: None,
            modes: None,
            run_state: "idle".to_string(),
        }
    }

    #[test]
    fn acp_images_are_combined_by_message_and_excluded_from_replay_events() {
        use std::io::Write;

        let dir = tempdir().unwrap();
        let store = SqliteStore::open(&dir.path().join("state.db")).unwrap();
        store.upsert_session(&sample_session("agy")).unwrap();
        let mut replay = tempfile::tempfile().unwrap();
        for (key, block) in [
            (
                "a",
                json!({"type":"image","data":"YWJj","mimeType":"image/png"}),
            ),
            ("a", json!({"type":"text","text":"caption"})),
            (
                "a",
                json!({"type":"image","data":"ZGVm","mimeType":"image/jpeg"}),
            ),
            (
                "b",
                json!({"type":"image","data":"YWJj","mimeType":"image/png"}),
            ),
        ] {
            let update =
                json!({"sessionUpdate":"user_message_chunk","messageId":key,"content":block});
            writeln!(replay, "{}", json!({"params":{"update":update}})).unwrap();
        }
        store.replace_acp("agy", replay, 10).unwrap();
        let page = store.history("agy", &json!({})).unwrap();
        let rows = page["messages"].as_array().unwrap();
        assert_eq!(rows.len(), 2);
        assert_eq!(rows[0]["text"], "caption");
        assert_eq!(rows[0]["images"], json!(["image-1.png", "image-2.jpg"]));
        assert_eq!(rows[1]["text"], "");
        assert_eq!(rows[1]["images"], json!(["image-1.png"]));
        let EventReplay::Events { events, .. } = store.events_after("agy", 0).unwrap() else {
            panic!("Missing replay events");
        };
        assert!(events
            .iter()
            .all(|e| e.payload["update"]["content"]["data"].is_null()));
    }

    #[test]
    fn acp_thought_and_reply_can_share_a_message_id() {
        use std::io::Write;

        let dir = tempdir().unwrap();
        let store = SqliteStore::open(&dir.path().join("state.db")).unwrap();
        store.upsert_session(&sample_session("agy")).unwrap();

        // Antigravity uses one step ID for both thought and answer chunks.
        let mut replay = tempfile::tempfile().unwrap();
        for (kind, text) in [
            ("agent_thought_chunk", "thinking"),
            ("agent_message_chunk", "answer"),
        ] {
            let update = json!({"sessionUpdate":kind,"messageId":"step-1","content":{"text":text}});
            writeln!(replay, "{}", json!({"params":{"update":update}})).unwrap();
        }
        store.replace_acp("agy", replay, 10).unwrap();
        let page = store.history("agy", &json!({})).unwrap();
        let messages = page["messages"].as_array().unwrap();
        assert_eq!(messages.len(), 2);
        assert_eq!(messages[0]["role"], "thought");
        assert_eq!(messages[0]["text"], "thinking");
        assert_eq!(messages[1]["role"], "assistant");
        assert_eq!(messages[1]["text"], "answer");
        assert_ne!(messages[0]["id"], messages[1]["id"]);

        let next = json!({"update":{"sessionUpdate":"agent_message_chunk",
            "messageId":"step-1","content":{"text":"!"}}});
        store
            .append_event("agy", "session/update", &next, 10)
            .unwrap();
        let delta = store
            .history("agy", &json!({"afterSeq":page["throughSeq"]}))
            .unwrap();
        let changed = delta["messages"].as_array().unwrap();
        assert_eq!(changed.len(), 1);
        assert_eq!(changed[0]["id"], messages[1]["id"]);
        assert_eq!(changed[0]["text"], "answer!");
    }

    #[test]
    fn native_fork_can_publish_history_before_session_metadata() {
        let dir = tempdir().unwrap();
        let store = SqliteStore::open(&dir.path().join("state.db")).unwrap();
        let snapshot = json!({"items":[{"sessionUpdate":"agent_message_chunk","content":{"text":"inherited"}}]});
        store.native_history("fork", None, &snapshot).unwrap();
        let mut fork = sample_session("fork");
        fork.harness_id = "codex".into();
        let session = store.upsert_session(&fork).unwrap();
        assert_eq!(session.latest_seq, 1);
        let page = store.history("fork", &json!({})).unwrap();
        assert_eq!(page["messages"][0]["text"], "inherited");
        let update =
            json!({"update":{"sessionUpdate":"user_message_chunk","content":{"text":"new"}}});
        assert_eq!(
            store
                .append_event("fork", "session/update", &update, 10)
                .unwrap()
                .0,
            2
        );
    }

    #[test]
    fn event_append_replay_trim_and_resync_required() {
        let dir = tempdir().unwrap();
        let store = SqliteStore::open(&dir.path().join("state.db")).unwrap();
        store.upsert_session(&sample_session("s1")).unwrap();

        for idx in 1..=6 {
            let (seq, _) = store
                .append_event(
                    "s1",
                    "session/update",
                    &json!({"sessionId": "s1", "update": {"n": idx}}),
                    3,
                )
                .unwrap();
            assert_eq!(seq, idx as u64);
        }

        // Only seq 4, 5, 6 remain due to max_events=3
        match store.events_after("s1", 3).unwrap() {
            EventReplay::Events { events, latest_seq } => {
                assert_eq!(latest_seq, 6);
                let seqs: Vec<u64> = events.iter().map(|e| e.seq).collect();
                assert_eq!(seqs, vec![4, 5, 6]);
            }
            EventReplay::ResyncRequired { .. } => panic!("expected events for afterSeq=3"),
        }

        // afterSeq=2 misses seq 3 -> must require resync
        match store.events_after("s1", 2).unwrap() {
            EventReplay::ResyncRequired { latest_seq } => assert_eq!(latest_seq, 6),
            EventReplay::Events { .. } => panic!("expected ResyncRequired for afterSeq=2"),
        }
    }

    #[test]
    fn approval_cas_and_startup_reset() {
        let dir = tempdir().unwrap();
        let store = SqliteStore::open(&dir.path().join("state.db")).unwrap();
        store.upsert_session(&sample_session("s1")).unwrap();
        store.update_session_run_state("s1", "waitingApproval").unwrap();

        store
            .insert_pending_approval(
                "ap-1",
                "s1",
                &json!("jetski-acp-front:3"),
                "run_command",
                &json!({"title": "echo hi"}),
                &json!([{"optionId": "allow"}]),
            )
            .unwrap();

        match store.resolve_approval_cas("ap-1", "allow", "iOS").unwrap() {
            ApprovalResolutionOutcome::Resolved(rec) => {
                assert_eq!(rec.resolved_option_id.as_deref(), Some("allow"));
                assert_eq!(rec.upstream_rpc_id, json!("jetski-acp-front:3"));
            }
            other => panic!("expected Resolved, got {other:?}"),
        }

        match store.resolve_approval_cas("ap-1", "deny", "macOS").unwrap() {
            ApprovalResolutionOutcome::AlreadyResolved => {}
            other => panic!("expected AlreadyResolved, got {other:?}"),
        }

        store
            .insert_pending_approval(
                "ap-2",
                "s1",
                &json!(99),
                "write_file",
                &json!({}),
                &json!([]),
            )
            .unwrap();
        store.reset_running_on_startup().unwrap();
        let sess = store.get_session("s1").unwrap().unwrap();
        assert_eq!(sess.run_state, "idle");
        assert!(store.list_pending_approvals(None).unwrap().is_empty());
    }

    #[test]
    fn rename_persists_over_harness_title_and_delete_tombstones_rediscovery() {
        let dir = tempdir().unwrap();
        let store = SqliteStore::open(&dir.path().join("state.db")).unwrap();
        store.upsert_session(&sample_session("s1")).unwrap();

        let renamed = store.rename_session("s1", "My Custom Title").unwrap().unwrap();
        assert_eq!(renamed.title, "My Custom Title");

        // Harness auto-title updates must not override user_title.
        store.update_session_title("s1", "Auto Harness Title").unwrap();
        let fetched = store.get_session("s1").unwrap().unwrap();
        assert_eq!(fetched.title, "My Custom Title");

        // Deleting removes session/events and creates tombstone blocking rediscovery.
        store
            .append_event("s1", "session/update", &json!({"n": 1}), 100)
            .unwrap();
        assert!(store.delete_session("s1").unwrap());
        assert!(store.is_session_deleted("s1").unwrap());
        assert!(store.get_session("s1").unwrap().is_none());
        assert!(!store
            .sync_discovered_session("s1", "agy", "/tmp", Some("Reimported"), None)
            .unwrap());
    }

    #[test]
    fn workspace_crud_and_soft_delete() {
        let dir = tempdir().unwrap();
        let store = SqliteStore::open(&dir.path().join("state.db")).unwrap();

        let ws = WorkspaceRecordRow {
            id: "ws-1".to_string(),
            host_id: "host-a".to_string(),
            display_name: "DragonFly gfx".to_string(),
            directories: json!([
                {"id": "d1", "path": "/home/dev/dfly-gpu/DragonFlyBSD"},
                {"id": "d2", "path": "/home/dev/dfly-gpu"},
                {"id": "d3", "path": "/home/dev/dfly-amdgpu/DragonFlyBSD"}
            ]),
            accent_color: "blue".to_string(),
            icon: "folder.fill".to_string(),
            pinned: true,
            sort_order: 0,
            default_execution_mode: Some("local".to_string()),
            default_harness_id: Some("agy".to_string()),
            updated_at: now_rfc3339(),
            deleted_at: None,
        };

        let saved = store.upsert_workspace("host-a", &ws).unwrap();
        assert_eq!(saved.host_id, "host-a");
        assert_eq!(saved.directories.as_array().unwrap().len(), 3);

        let listed = store.list_workspaces("host-a").unwrap();
        assert_eq!(listed.len(), 1);
        assert_eq!(listed[0].display_name, "DragonFly gfx");
        assert_eq!(listed[0].directories.as_array().unwrap().len(), 3);

        let mut updated = saved.clone();
        updated.display_name = "DragonFly Kernel".to_string();
        updated.pinned = false;
        store.upsert_workspace("host-a", &updated).unwrap();
        let listed2 = store.list_workspaces("host-a").unwrap();
        assert_eq!(listed2.len(), 1);
        assert_eq!(listed2[0].display_name, "DragonFly Kernel");
        assert!(!listed2[0].pinned);

        assert!(store.delete_workspace("ws-1").unwrap());
        assert!(store.list_workspaces("host-a").unwrap().is_empty());
        assert!(!store.delete_workspace("ws-1").unwrap());
    }
}
