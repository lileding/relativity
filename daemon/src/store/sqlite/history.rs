// Message positions are immutable. Revisions track updates even for off-screen tools.
use super::{now_rfc3339, SqliteStore, StoreError};
use crate::workspace::attachment::{input_bytes, CHUNK_SIZE};
use base64::{engine::general_purpose::STANDARD, Engine};
use rusqlite::{params, Connection, OptionalExtension};
use serde_json::{json, Value};
use std::io::{BufRead, BufReader, Seek};

type Result<T> = std::result::Result<T, StoreError>;

pub(super) fn initialize(db: &mut Connection) -> Result<()> {
    let tx = db.transaction()?;
    tx.execute_batch(
        "
        CREATE TABLE IF NOT EXISTS messages (
            session TEXT NOT NULL, position INTEGER NOT NULL, revision INTEGER NOT NULL,
            tool TEXT, preview TEXT NOT NULL, detail TEXT,
            PRIMARY KEY(session, position), UNIQUE(session,tool));
        CREATE TABLE IF NOT EXISTS input_images (
            session TEXT NOT NULL, position INTEGER NOT NULL, name TEXT NOT NULL, bytes BLOB NOT NULL,
            PRIMARY KEY(session,position,name),
            FOREIGN KEY(session,position) REFERENCES messages(session,position) ON UPDATE CASCADE ON DELETE CASCADE);
        CREATE UNIQUE INDEX IF NOT EXISTS message_identity ON messages(session,json_extract(preview,'$.id'));
        CREATE INDEX IF NOT EXISTS message_revisions ON messages(session,revision);
        CREATE TABLE IF NOT EXISTS history_state (
            session TEXT PRIMARY KEY, reset INTEGER NOT NULL DEFAULT 0,
            cursor TEXT, usage TEXT, commands TEXT);
    ",
    )?;
    {
        let mut ids=tx.prepare("SELECT session_id FROM sessions WHERE session_id NOT IN (SELECT session FROM history_state)
            AND EXISTS(SELECT 1 FROM session_events e WHERE e.session_id=sessions.session_id)")?;
        let missing = ids
            .query_map([], |r| r.get::<_, String>(0))?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        let mut events = tx.prepare(
            "SELECT seq,ts,payload_json FROM session_events WHERE session_id=? ORDER BY seq",
        )?;
        for id in missing {
            tx.execute("INSERT INTO history_state(session) VALUES (?)", [&id])?;
            let mut rows = events.query([&id])?;
            while let Some(row) = rows.next()? {
                let payload: Value = serde_json::from_str(&row.get::<_, String>(2)?)?;
                record(
                    &tx,
                    &id,
                    row.get(0)?,
                    &row.get::<_, String>(1)?,
                    &payload["update"],
                )?;
            }
        }
    }
    tx.commit()?;
    Ok(())
}

// Native item IDs are scoped to the turn and the containing session.
fn identify(item: &mut Value, update: &Value) {
    if let Some(key) = update["itemId"].as_str().filter(|s| !s.is_empty()) {
        let turn = update["turnId"].as_str().unwrap_or_default();
        item["id"] = json!(format!("codex:{}", json!([turn, key])));
        item["itemId"] = json!(key);
        item["turnId"] = json!(turn);
    } else if let Some(key) = update["messageId"].as_str().filter(|s| !s.is_empty()) {
        item["id"] = json!(format!("acp:{}", json!([item["role"], key])));
        item["itemId"] = json!(key);
    }
}

pub(super) fn record(db: &Connection, id: &str, seq: i64, ts: &str, update: &Value) -> Result<()> {
    let kind = update["sessionUpdate"].as_str().unwrap_or_default();
    if matches!(kind, "usage_update" | "available_commands_update") {
        let column = if kind == "usage_update" {
            "usage"
        } else {
            "commands"
        };
        db.execute(
            &format!("UPDATE history_state SET {column}=? WHERE session=?"),
            params![update.to_string(), id],
        )?;
        return Ok(());
    }
    let role = match kind {
        "agent_message_chunk" => "assistant",
        "agent_thought_chunk" => "thought",
        "user_message_chunk" => "user",
        "tool_call" | "tool_call_update" => "tool",
        _ => return Ok(()),
    };
    let mut item = json!({"id":seq.to_string(),"position":seq,"role":role,"timestamp":ts,"firstSeq":seq,"text":""});
    identify(&mut item, update);
    let mut tool = None;
    if role == "tool" {
        let call_id = update["toolCallId"]
            .as_str()
            .filter(|s| !s.is_empty())
            .map(str::to_owned)
            .unwrap_or_else(|| format!("anonymous-{seq}"));
        let key = if item["itemId"].is_string() {
            item["id"].as_str().unwrap().to_owned()
        } else {
            call_id.clone()
        };
        if let Some(saved) = db
            .query_row(
                "SELECT COALESCE(detail,preview) FROM messages WHERE session=? AND tool=?",
                params![id, key],
                |r| r.get::<_, String>(0),
            )
            .optional()?
        {
            item = serde_json::from_str(&saved)?;
        } else {
            item["toolCall"] = json!({"toolCallId":call_id,"name":update["name"].as_str().or(update["title"].as_str()).unwrap_or("tool"),"status":"pending"});
        }
        apply_tool(&mut item, update);
        tool = Some(key);
    } else {
        let image = role == "user" && update["content"]["type"] == "image";
        let text = update["content"]["text"].as_str().unwrap_or_default();
        if !image && !update["content"]["text"].is_string() {
            return Ok(());
        }
        let identified = item["itemId"].is_string();
        let saved: Option<String> = if identified {
            db.query_row("SELECT COALESCE(detail,preview) FROM messages WHERE session=? AND json_extract(preview,'$.id')=?",
                params![id,item["id"].as_str()], |r|r.get(0)).optional()?
        } else {
            db.query_row("SELECT COALESCE(detail,preview) FROM messages WHERE session=? ORDER BY position DESC LIMIT 1",
                [id], |r|r.get(0)).optional()?
        };
        if let Some(saved) = saved {
            let previous: Value = serde_json::from_str(&saved)?;
            if identified || (previous["role"] == role && previous["itemId"].is_null()) {
                item = previous;
            }
        }
        if update["complete"] == true {
            item["text"] = json!(text);
        } else if !text.is_empty() || image || update["inputImages"].is_array() {
            item["text"] = json!(format!(
                "{}{text}",
                item["text"].as_str().unwrap_or_default()
            ));
        } else {
            return Ok(());
        }
    }
    save(db, id, seq, item, tool.as_deref(), update)
}

fn apply_tool(item: &mut Value, update: &Value) {
    let call = &mut item["toolCall"];
    for field in ["name", "title", "kind", "status", "rawInput", "rawOutput"] {
        if !update[field].is_null() {
            call[field] = update[field].clone();
        }
    }
    if update["rawInput"].is_null() && !update["args"].is_null() {
        call["rawInput"] = update["args"].clone();
    }
    for part in update["content"].as_array().into_iter().flatten() {
        if part["type"] == "diff" && part["newText"].is_string() {
            call["diffText"] = part["newText"].clone();
            break;
        }
        if let Some(text) = part["content"]["text"]
            .as_str()
            .filter(|s| s.contains("@@") || s.starts_with("diff --git"))
        {
            call["diffText"] = json!(text);
            break;
        }
    }
    item["text"] = call.get("title").unwrap_or(&call["name"]).clone();
}

fn prepare_inputs(
    db: &Connection,
    id: &str,
    item: &mut Value,
    update: &Value,
) -> Result<Vec<(String, Vec<u8>)>> {
    if item["role"] != "user" {
        return Ok(Vec::new());
    }
    let mut names = Vec::new();
    let blocks = if let Some(images) = update["inputImages"].as_array() {
        // Codex emits complete input lists on both item/started and item/completed.
        if item["images"].is_array() {
            db.execute(
                "DELETE FROM input_images WHERE session=? AND position=?",
                params![id, item["position"].as_i64()],
            )?;
            item.as_object_mut().expect("message").remove("images");
        }
        images.as_slice()
    } else if update["content"]["type"] == "image" {
        // ACP sends one content block at a time under the same message ID.
        if let Some(previous) = item["images"].as_array() {
            names = previous.clone();
        }
        std::slice::from_ref(&update["content"])
    } else {
        return Ok(Vec::new());
    };
    let mut inputs = Vec::new();
    for block in blocks {
        let index = names.len() + 1;
        if let Some((ext, bytes)) = input_bytes(block) {
            let name = format!("image-{index}.{ext}");
            names.push(json!(name));
            inputs.push((name, bytes));
        } else {
            names.push(json!(format!("unavailable-{index}")));
        }
    }
    if !names.is_empty() {
        item["images"] = Value::Array(names);
    }
    Ok(inputs)
}

fn save(
    db: &Connection,
    id: &str,
    seq: i64,
    mut item: Value,
    tool: Option<&str>,
    update: &Value,
) -> Result<()> {
    if item["role"] == "assistant" && update["questions"].is_array() {
        item["questions"] = update["questions"].clone();
    }
    item["lastSeq"] = json!(seq);
    let position = item["position"].as_i64().expect("message position");
    let inputs = prepare_inputs(db, id, &mut item, update)?;
    let mut detail = None;
    if tool.is_some() || item["text"].as_str().is_some_and(|s| s.len() > 64 * 1024) {
        let full = item.clone();
        if let Some(fields) = item["toolCall"].as_object_mut() {
            fields.remove("rawOutput");
            fields.remove("diffText");
            if !fields
                .get("rawInput")
                .is_some_and(|v| v["questions"].is_array() && v.to_string().len() < 64 * 1024)
            {
                fields.remove("rawInput");
            }
        }
        {
            let field = &mut item["text"];
            if let Some(s) = field.as_str().filter(|s| s.len() > 4096) {
                *field = json!(s.chars().take(1024).collect::<String>() + "…");
            }
        }
        for key in ["title", "name"] {
            if let Some(text) = item["toolCall"][key].as_str().filter(|s| s.len() > 4096) {
                item["toolCall"][key] = json!(text.chars().take(1024).collect::<String>() + "…");
            }
        }
        if item != full {
            item["hasDetail"] = json!(true);
            detail = Some(full.to_string());
        }
    }
    db.execute("INSERT INTO messages(session,position,revision,tool,preview,detail) VALUES (?,?,?,?,?,?)
        ON CONFLICT(session,position) DO UPDATE SET revision=excluded.revision,preview=excluded.preview,detail=excluded.detail",
        params![id,position,seq,tool,item.to_string(),detail])?;
    for (name, bytes) in inputs {
        db.execute(
            "INSERT INTO input_images(session,position,name,bytes) VALUES (?,?,?,?)",
            params![id, position, name, bytes],
        )?;
    }
    Ok(())
}

// Keep the previous projection inside this transaction until we know whether
// the harness changed anything. An identical replay retains all reading cursors.
fn stage_previous(db: &Connection, id: &str) -> Result<String> {
    let previous = uuid::Uuid::new_v4().to_string();
    db.execute(
        "UPDATE messages SET session=? WHERE session=?",
        params![previous, id],
    )?;
    db.execute(
        "UPDATE history_state SET session=? WHERE session=?",
        params![previous, id],
    )?;
    Ok(previous)
}

fn same_history(db: &Connection, previous: &str, id: &str) -> Result<bool> {
    // Usage and commands may arrive after session/load has already returned.
    let same_state: bool = db.query_row(
        "SELECT EXISTS(SELECT 1 FROM history_state a, history_state b
            WHERE a.session=? AND b.session=? AND a.cursor IS b.cursor
            AND (b.usage IS NULL OR a.usage IS b.usage)
            AND (b.commands IS NULL OR a.commands IS b.commands))",
        params![previous, id],
        |row| row.get(0),
    )?;
    if !same_state {
        return Ok(false);
    }
    // An edited input may keep the same filename and text.
    let changed: bool = db.query_row(
        "SELECT EXISTS(SELECT 1 FROM input_images a
        LEFT JOIN input_images b ON b.session=?2 AND b.position=a.position AND b.name=a.name
        WHERE a.session=?1 AND a.bytes IS NOT b.bytes)",
        params![previous, id],
        |row| row.get(0),
    )?;
    if changed {
        return Ok(false);
    }
    // Local sequence numbers, fallback IDs and receipt times vary on each replay.
    let sql = "SELECT json_remove(COALESCE(detail,preview),'$.id','$.position',
        '$.timestamp','$.firstSeq','$.lastSeq') FROM messages WHERE session=? ORDER BY position";
    let mut old = db.prepare(sql)?;
    let mut new = db.prepare(sql)?;
    let mut before = old.query([previous])?;
    let mut after = new.query([id])?;
    loop {
        match (before.next()?, after.next()?) {
            (None, None) => return Ok(true),
            (Some(a), Some(b)) if a.get_ref(0)? == b.get_ref(0)? => {}
            _ => return Ok(false),
        }
    }
}

fn finish_snapshot(tx: rusqlite::Transaction<'_>, previous: &str, id: &str) -> Result<()> {
    if same_history(&tx, previous, id)? {
        tx.rollback()?;
    } else {
        tx.execute("DELETE FROM messages WHERE session=?", [previous])?;
        tx.execute("DELETE FROM history_state WHERE session=?", [previous])?;
        tx.commit()?;
    }
    Ok(())
}

impl SqliteStore {
    pub(crate) fn input_image(
        &self,
        id: &str,
        key: &str,
        name: &str,
        offset: u64,
    ) -> Result<Value> {
        let db = self.conn.lock().unwrap();
        let (total, bytes): (u64, Vec<u8>) = db.query_row(
            "SELECT length(i.bytes),substr(i.bytes,?4+1,?5)
            FROM messages m JOIN input_images i ON i.session=m.session AND i.position=m.position
            WHERE m.session=?1 AND json_extract(m.preview,'$.id')=?2 AND i.name=?3 AND ?4<length(i.bytes)",
            params![id, key, name, offset, CHUNK_SIZE],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )?;
        Ok(json!({"total":total,"data":STANDARD.encode(bytes)}))
    }

    pub(crate) fn message(&self, id: &str, key: &str) -> Result<Value> {
        let db = self.conn.lock().unwrap();
        let text: String = db.query_row(
            "SELECT COALESCE(detail,preview) FROM messages WHERE session=? AND json_extract(preview,'$.id')=?",
            params![id, key],
            |r| r.get(0),
        )?;
        Ok(serde_json::from_str(&text)?)
    }

    pub(crate) fn history(&self, id: &str, query: &Value) -> Result<Value> {
        let db = self.conn.lock().unwrap();
        let (seq, reset, has_source, usage, commands) = db.query_row(
            "SELECT latest_seq,COALESCE(reset,0),harness_id='codex' AND cursor IS NOT NULL,usage,commands
             FROM sessions LEFT JOIN history_state ON session=session_id WHERE session_id=?",
            [id],
            |r| {
                Ok((
                    r.get::<_, i64>(0)?,
                    r.get::<_, i64>(1)?,
                    r.get::<_, bool>(2)?,
                    r.get::<_, Option<String>>(3)?,
                    r.get::<_, Option<String>>(4)?,
                ))
            },
        )?;
        let limit = query["limit"].as_u64().unwrap_or(30).clamp(1, 30) as usize;
        let before = query["before"].as_i64();
        let after = query["after"].as_i64();
        let since = query["afterSeq"].as_i64().unwrap_or(0);
        let mut delta =
            before.is_none() && after.is_none() && since > 0 && since >= reset && since <= seq;
        let mut messages = Vec::<Value>::new();
        let more = loop {
            let (predicate, bound) = if delta {
                ("revision>? ORDER BY revision", since)
            } else if let Some(after) = after {
                ("position>? ORDER BY position", after)
            } else {
                (
                    "position<? ORDER BY position DESC",
                    before.unwrap_or(i64::MAX),
                )
            };
            let mut stmt = db.prepare(&format!(
                "SELECT preview FROM messages WHERE session=? AND {predicate} LIMIT ?"
            ))?;
            let mut rows = stmt.query(params![id, bound, limit + 1])?;
            let mut size = 0;
            let mut more = false;
            while let Some(row) = rows.next()? {
                let data: String = row.get(0)?;
                size += data.len();
                if messages.len() == limit || (size > 256 * 1024 && !messages.is_empty()) {
                    more = true;
                    break;
                }
                messages.push(serde_json::from_str(&data)?);
            }
            if delta && more {
                // A stale client gets a fresh tail. Missing pages remain reachable by position.
                delta = false;
                messages.clear();
                continue;
            }
            break more;
        };
        messages.sort_by_key(|m| m["position"].as_i64());
        let older = messages
            .first()
            .filter(|_| after.is_none() && (more || has_source))
            .map(|m| &m["position"]);
        let newer = messages
            .last()
            .filter(|_| after.is_some() && more)
            .map(|m| &m["position"]);
        Ok(
            json!({"messages":messages,"olderCursor":older,"newerCursor":newer,"hasMore":older.is_some(),
            "throughSeq":seq,"delta":delta,"generation":reset,
            "usage":usage.map(|s|serde_json::from_str::<Value>(&s)).transpose()?,
            "commands":commands.map(|s|serde_json::from_str::<Value>(&s)).transpose()?}),
        )
    }

    pub(crate) fn older_source(&self, id: &str, before: i64) -> Result<Option<String>> {
        let db = self.conn.lock().unwrap();
        Ok(db
            .query_row(
                "SELECT cursor FROM history_state WHERE session=?1
            AND EXISTS (SELECT 1 FROM sessions WHERE session_id=?1 AND harness_id='codex')
            AND NOT EXISTS
            (SELECT 1 FROM messages WHERE session=?1 AND position<?2)",
                params![id, before],
                |r| r.get(0),
            )
            .optional()?
            .flatten())
    }

    pub(crate) fn claude_cursor(&self, id: &str) -> Result<Option<String>> {
        let db = self.conn.lock().unwrap();
        Ok(db
            .query_row(
                "SELECT cursor FROM history_state WHERE session=?",
                [id],
                |r| r.get(0),
            )
            .optional()?
            .flatten())
    }

    pub(crate) fn replace_acp(&self, id: &str, file: std::fs::File, limit: usize) -> Result<()> {
        self.commit_replay(id, file, limit, None, None)
    }

    pub(crate) fn commit_replay(
        &self,
        id: &str,
        mut file: std::fs::File,
        limit: usize,
        after: Option<&str>,
        cursor: Option<&str>,
    ) -> Result<()> {
        file.rewind()?;
        let mut db = self.conn.lock().unwrap();
        let tx = db.transaction()?;
        let prev: i64 = tx.query_row(
            "SELECT latest_seq FROM sessions WHERE session_id=?",
            [id],
            |r| r.get(0),
        )?;
        let previous = if let Some(expected) = after {
            if tx.execute(
                "UPDATE history_state SET cursor=? WHERE session=? AND cursor=?",
                params![cursor, id, expected],
            )? == 0
            {
                return Err(StoreError::Replay(std::io::Error::other(
                    "Stale Claude history cursor",
                )));
            }
            None
        } else {
            let previous = stage_previous(&tx, id)?;
            tx.execute("DELETE FROM session_events WHERE session_id=?", [id])?;
            tx.execute(
                "INSERT OR REPLACE INTO history_state(session,reset,cursor) VALUES (?,?,?)",
                params![id, prev + 1, cursor],
            )?;
            Some(previous)
        };
        let mut seq = prev;
        let ts = now_rfc3339();
        for line in BufReader::new(file).lines() {
            let mut message: Value = serde_json::from_str(&line?)?;
            let params = &mut message["params"];
            if params["update"]["sessionUpdate"] == "cursor_update" {
                continue;
            }
            seq += 1;
            record(&tx, id, seq, &ts, &params["update"])?;
            crate::workspace::attachment::strip_input_data(params);
            params["_meta"] = json!({"relativitySeq":seq,"ts":ts});
            tx.execute("INSERT INTO session_events(session_id,seq,ts,method,payload_json) VALUES (?,?,?,'session/update',?)",params![id,seq,ts,params.to_string()])?;
        }
        if limit > 0 {
            tx.execute(
                "DELETE FROM session_events WHERE session_id=? AND seq<=?",
                params![id, seq - limit as i64],
            )?;
        }
        // Even a rollback to an empty transcript invalidates every previous cursor.
        tx.execute(
            "UPDATE sessions SET latest_seq=? WHERE session_id=?",
            params![seq.max(prev + i64::from(previous.is_some())), id],
        )?;
        if let Some(previous) = previous {
            finish_snapshot(tx, &previous, id)
        } else {
            Ok(tx.commit()?)
        }
    }

    pub(crate) fn native_history(
        &self,
        id: &str,
        source: Option<&str>,
        page: &Value,
    ) -> Result<()> {
        let mut db = self.conn.lock().unwrap();
        let tx = db.transaction()?;
        let cursor = page["cursor"]
            .as_object()
            .map(|_| page["cursor"].to_string());
        let mut previous = None;
        if let Some(expected) = source {
            if tx.execute(
                "UPDATE history_state SET cursor=? WHERE session=? AND cursor=?",
                params![cursor, id, expected],
            )? == 0
            {
                return Ok(());
            }
        } else {
            previous = Some(stage_previous(&tx, id)?);
            tx.execute("DELETE FROM session_events WHERE session_id=?", [id])?;
            tx.execute(
                "UPDATE sessions SET latest_seq=latest_seq+1 WHERE session_id=?",
                [id],
            )?;
            // A fork can emit the snapshot before its session row is inserted.
            tx.execute(
                "INSERT OR REPLACE INTO history_state(session,reset,cursor)
                 VALUES (?1, COALESCE((SELECT latest_seq FROM sessions WHERE session_id=?1),1), ?2)",
                params![id,cursor],
            )?;
        }
        let seq: i64 = tx.query_row(
            "SELECT reset FROM history_state WHERE session=?",
            [id],
            |r| r.get(0),
        )?;
        let mut position: i64 = tx.query_row(
            "SELECT COALESCE(MIN(position),1) FROM messages WHERE session=?",
            [id],
            |r| r.get(0),
        )?;
        // Native items are complete. Assign non-positive positions so live events can append by seq.
        for update in page["items"].as_array().into_iter().flatten().rev() {
            position -= 1;
            let role = match update["sessionUpdate"].as_str() {
                Some("user_message_chunk") => "user",
                Some("agent_message_chunk") => "assistant",
                Some("agent_thought_chunk") => "thought",
                Some("tool_call" | "tool_call_update") => "tool",
                _ => continue,
            };
            let mut item = json!({"id":position.to_string(),"position":position,"role":role,"text":update["content"]["text"].as_str().unwrap_or_default()});
            identify(&mut item, update);
            let tool = update["toolCallId"].as_str();
            if let Some(key) = tool {
                item["toolCall"] = json!({"toolCallId":key, "name":"tool", "status":"pending"});
                apply_tool(&mut item, update);
            }
            let storage_key = tool.map(|key| {
                if item["itemId"].is_string() {
                    item["id"].as_str().unwrap().to_owned()
                } else {
                    key.to_owned()
                }
            });
            save(&tx, id, seq, item, storage_key.as_deref(), update)?;
        }
        if let Some(previous) = previous {
            finish_snapshot(tx, &previous, id)
        } else {
            tx.commit()?;
            Ok(())
        }
    }
}
