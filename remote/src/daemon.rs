use crate::agent_history::{Conversation, History};
use crate::codex_binding::Bindings;
use crate::paste::{PasteBatch, PasteStore};
use crate::protocol::*;
use crate::session::{compact_session_info, Attachment, Session, SessionInfo};
use crate::transport::*;
use serde::Serialize;
use serde_json::{json, Value};
use std::collections::HashMap;
use std::io::{self, Write};
use std::net::{SocketAddr, TcpListener};
use std::path::Path;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{Duration, Instant};

const ACCEPT_BACKOFF: Duration = Duration::from_millis(50);

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum AcceptAction {
    Retry,
    Backoff,
    Fatal,
}

fn classify_accept_error(error: &io::Error) -> AcceptAction {
    if matches!(
        error.kind(),
        io::ErrorKind::Interrupted
            | io::ErrorKind::WouldBlock
            | io::ErrorKind::ConnectionAborted
            | io::ErrorKind::ConnectionReset
    ) {
        return AcceptAction::Retry;
    }
    if error.kind() == io::ErrorKind::OutOfMemory
        || matches!(
            error.raw_os_error(),
            Some(libc::EMFILE | libc::ENFILE | libc::ENOMEM | libc::ENOBUFS)
        )
    {
        return AcceptAction::Backoff;
    }
    AcceptAction::Fatal
}

fn handle_accept_error(error: &io::Error, backoff: Duration) -> bool {
    match classify_accept_error(error) {
        AcceptAction::Retry => true,
        AcceptAction::Backoff => {
            thread::sleep(backoff);
            true
        }
        AcceptAction::Fatal => false,
    }
}

struct ConcurrencyLimit {
    max: usize,
    active: AtomicUsize,
}

impl ConcurrencyLimit {
    fn new(max: usize) -> Self {
        Self {
            max,
            active: AtomicUsize::new(0),
        }
    }

    fn try_acquire(self: &Arc<Self>) -> Option<Permit> {
        let mut current = self.active.load(Ordering::Acquire);
        while current < self.max {
            match self.active.compare_exchange_weak(
                current,
                current + 1,
                Ordering::AcqRel,
                Ordering::Acquire,
            ) {
                Ok(_) => {
                    return Some(Permit {
                        limit: self.clone(),
                    });
                }
                Err(observed) => current = observed,
            }
        }
        None
    }

    #[cfg(test)]
    fn active(&self) -> usize {
        self.active.load(Ordering::Acquire)
    }
}

struct Permit {
    limit: Arc<ConcurrencyLimit>,
}

impl Drop for Permit {
    fn drop(&mut self) {
        self.limit.active.fetch_sub(1, Ordering::AcqRel);
    }
}

fn accept_tcp_loop(
    mut accept: impl FnMut() -> io::Result<(std::net::TcpStream, SocketAddr)>,
    authorize: impl Fn(SocketAddr) -> io::Result<()> + Send + Sync + 'static,
    daemon: Arc<Daemon>,
    pre_auth: Arc<ConcurrencyLimit>,
    backoff: Duration,
) {
    let authorize = Arc::new(authorize);
    loop {
        let (stream, peer) = match accept() {
            Ok(pair) => pair,
            Err(error) => {
                if handle_accept_error(&error, backoff) {
                    continue;
                }
                return;
            }
        };
        let Some(conn_permit) = daemon.connections.try_acquire() else {
            drop(stream);
            continue;
        };
        let Some(auth_permit) = pre_auth.try_acquire() else {
            drop(conn_permit);
            drop(stream);
            continue;
        };
        let daemon = daemon.clone();
        let authorize = authorize.clone();
        let _ = thread::Builder::new().spawn(move || {
            let authorized = authorize(peer).is_ok();
            drop(auth_permit);
            if !authorized {
                return;
            }
            let _ = daemon.handle_permitted(Stream::Tcp(stream), conn_permit);
        });
    }
}

pub struct Daemon {
    sessions: Arc<Mutex<HashMap<String, Arc<Session>>>>,
    /// Reservation key to the session ID it is spawning.
    starting: Mutex<HashMap<String, String>>,
    shutting_down: AtomicBool,
    connections: Arc<ConcurrencyLimit>,
    instance_id: String,
    paste_store: PasteStore,
    state_path: std::path::PathBuf,
    history: Arc<History>,
    bindings: Arc<Bindings>,
}

struct PendingPaste {
    session: Arc<Session>,
    attachment: Arc<Attachment>,
    client_id: String,
    batch: PasteBatch,
}

impl Daemon {
    pub fn new(state: &Path) -> io::Result<Arc<Self>> {
        Ok(Arc::new(Self {
            sessions: Arc::new(Mutex::new(HashMap::new())),
            starting: Mutex::new(HashMap::new()),
            shutting_down: AtomicBool::new(false),
            connections: Arc::new(ConcurrencyLimit::new(MAX_CONNECTIONS)),
            instance_id: new_id()?,
            paste_store: PasteStore::new(state)?,
            state_path: state.into(),
            history: History::open(state)?,
            bindings: Arc::new(Bindings::default()),
        }))
    }

    pub fn serve(
        state: &Path,
        listen: Option<u16>,
        tailscale: std::path::PathBuf,
        allow: Vec<String>,
    ) -> io::Result<()> {
        let _lock = lock_state(state)?;
        let mut listener = LocalListener::bind(state)?;
        let daemon = Self::new(state)?;
        if let Some(port) = listen {
            let policy = Arc::new(TailnetPolicy {
                executable: tailscale,
                allow,
            });
            let pre_auth = Arc::new(ConcurrencyLimit::new(MAX_PRE_AUTH_CONNECTIONS));
            for ip in policy.addresses()? {
                let listener = TcpListener::bind(SocketAddr::new(ip, port))?;
                let policy = policy.clone();
                let daemon = daemon.clone();
                let pre_auth = pre_auth.clone();
                thread::spawn(move || {
                    accept_tcp_loop(
                        || listener.accept(),
                        move |peer| policy.authorize(peer),
                        daemon,
                        pre_auth,
                        ACCEPT_BACKOFF,
                    );
                });
            }
        }
        loop {
            let stream = match listener.accept() {
                Ok(stream) => stream,
                Err(error) => {
                    if handle_accept_error(&error, ACCEPT_BACKOFF) {
                        continue;
                    }
                    return Err(error);
                }
            };
            let Some(conn_permit) = daemon.connections.try_acquire() else {
                drop(stream);
                continue;
            };
            let daemon = daemon.clone();
            let _ = thread::Builder::new().spawn(move || {
                let _ = daemon.handle_permitted(stream, conn_permit);
            });
        }
    }

    #[cfg(test)]
    pub fn handle(&self, stream: Stream) -> io::Result<()> {
        let Some(permit) = self.connections.try_acquire() else {
            return Ok(());
        };
        self.handle_permitted(stream, permit)
    }

    fn handle_permitted(&self, mut stream: Stream, _permit: Permit) -> io::Result<()> {
        stream.deadlines(Duration::from_secs(10), Duration::from_secs(10))?;
        server_handshake(&mut stream)?;
        let mut pending_paste = None;
        loop {
            let request = read_frame(&mut stream)?;
            if request.kind == "attach" {
                // Drop any abandoned upload before entering attach mode so its
                // staging directory is removed immediately instead of after detach.
                drop(pending_paste);
                let result = self.session(&request).and_then(|session| {
                    let client_id = request
                        .client_id
                        .as_deref()
                        .ok_or_else(|| invalid("A client ID is required"))?;
                    if !is_uuid(client_id) {
                        return Err(invalid("Invalid client ID"));
                    }
                    stream.deadlines(Duration::from_secs(30), Duration::from_secs(10))?;
                    let attachment = Attachment::new(client_id.to_ascii_lowercase(), &stream)?;
                    if let Err(error) = session.attach(attachment.clone(), &request) {
                        session.detach(&attachment);
                        // Send the failure frame before disconnect shuts down the socket.
                        let _ = write_frame(&mut stream, &Frame::failure(&request, error));
                        attachment.disconnect();
                        return Ok(());
                    }
                    let mut final_error = None;
                    loop {
                        match read_frame(&mut stream) {
                            Ok(frame) if frame.kind == "detach" => break,
                            Ok(frame) => {
                                if let Err(error) = session.handle(&attachment, &frame) {
                                    final_error = Some(Frame::failure(&frame, error));
                                    break;
                                }
                            }
                            Err(_) => break,
                        }
                    }
                    session.detach(&attachment);
                    if let Some(error_frame) = final_error {
                        // Drain the failure frame through the writer thread before shutdown.
                        attachment.flush_and_disconnect(error_frame);
                    } else {
                        attachment.disconnect();
                    }
                    Ok(())
                });
                if let Err(error) = result {
                    let _ = write_frame(&mut stream, &Frame::failure(&request, error));
                }
                return Ok(());
            }
            let result = if request.kind.starts_with("paste") {
                let result = self.paste_request(&request, &mut pending_paste);
                if result.is_err() {
                    pending_paste = None;
                }
                result
            } else {
                if request.kind == "agentHook" {
                    self.wait_until_started(&request);
                    let hook = request
                        .hook
                        .as_ref()
                        .ok_or_else(|| invalid("A native Agent hook is required"));
                    hook.and_then(|hook| {
                        if hook.provider == "codex"
                            && stream
                                .peer_pid()
                                .and_then(|peer| {
                                    crate::agent_process::shared_codex_service(
                                        peer,
                                        hook.reporter_pid,
                                    )
                                })
                                .is_some()
                        {
                            let sessions: Vec<_> =
                                self.sessions.lock().unwrap().values().cloned().collect();
                            self.bindings.accept(hook, stream.peer_pid(), &sessions)?;
                        } else {
                            self.session(&request)?
                                .accept_hook(hook, stream.peer_pid())?;
                        }
                        Ok(json!({"accepted": true}))
                    })
                } else {
                    self.request(&request)
                }
            };
            let response = match result {
                Ok(result) => Frame::success(&request, result),
                Err(error) => Frame::failure(&request, error),
            };
            let wrote_original = write_response(&mut stream, &request, &response)?;
            if request.kind == "shutdown" && wrote_original && response.error.is_none() {
                thread::sleep(Duration::from_millis(600));
                std::process::exit(0);
            }
        }
    }

    fn paste_request(
        &self,
        request: &Frame,
        pending: &mut Option<PendingPaste>,
    ) -> io::Result<Value> {
        let session = self.session(request)?;
        let client_id = request
            .client_id
            .as_deref()
            .filter(|id| is_uuid(id))
            .ok_or_else(|| invalid("A valid paste client ID is required"))?
            .to_ascii_lowercase();
        let attachment =
            session.with_active_client(&client_id, |attachment| Ok(attachment.clone()))?;
        if request.kind == "pasteStart" {
            if pending.is_some() {
                return Err(invalid("A paste upload is already in progress"));
            }
            let batch = self
                .paste_store
                .begin(request.paste_files.as_deref().unwrap_or(&[]))?;
            let upload_id = batch.id.clone();
            *pending = Some(PendingPaste {
                session,
                attachment,
                client_id,
                batch,
            });
            return Ok(json!({ "uploadId": upload_id }));
        }
        let upload = pending
            .as_mut()
            .ok_or_else(|| invalid("Start a paste upload first"))?;
        if !Arc::ptr_eq(&upload.session, &session)
            || !Arc::ptr_eq(&upload.attachment, &attachment)
            || upload.client_id != client_id
            || request.upload_id.as_deref() != Some(&upload.batch.id)
        {
            return Err(invalid(
                "Paste upload belongs to a different session or client",
            ));
        }
        match request.kind.as_str() {
            "pasteChunk" => upload.batch.write(request),
            "pasteCommit" => {
                upload.batch.prepare_commit()?;
                // The rename is the only filesystem operation under the session
                // lock: claim/detach cannot race a successful commit.
                let committed = session.with_active_client(&client_id, |current| {
                    if !Arc::ptr_eq(current, &upload.attachment) {
                        return Err(invalid("The paste attachment was replaced"));
                    }
                    upload.batch.commit()
                })?;
                // Clear completed upload state so subsequent pasteStart frames
                // on the same connection are accepted and session/attachment
                // references are released promptly.
                *pending = None;
                Ok(committed)
            }
            "pasteAbort" => {
                *pending = None;
                Ok(json!({ "aborted": true }))
            }
            _ => Err(invalid("Unknown paste request")),
        }
    }

    pub fn request(&self, request: &Frame) -> io::Result<Value> {
        match request.kind.as_str() {
            "hello" => Ok(
                json!({ "instanceID": self.instance_id, "protocolVersion": VERSION, "platform": std::env::consts::OS,
                    "daemonPID": std::process::id(), "capabilities": ["agentHistory", "agentResume", "agentFork", "processes", "catalogPagination"] }),
            ),
            "projects" => {
                let mut projects: Vec<String> = {
                    let sessions = self.sessions.lock().unwrap();
                    sessions
                        .values()
                        .map(|session| session.project().to_owned())
                        .collect()
                };
                projects.extend(self.history.projects());
                projects.sort();
                projects.dedup();
                Ok(json!(projects))
            }
            "list" => {
                let project = self.existing_project_path(
                    request
                        .project
                        .as_deref()
                        .ok_or_else(|| invalid("A project directory is required"))?,
                )?;
                let matching: Vec<Arc<Session>> = {
                    let sessions = self.sessions.lock().unwrap();
                    sessions
                        .values()
                        .filter(|session| session.project() == project)
                        .cloned()
                        .collect()
                };
                // Refresh session metadata outside the registry lock and only for this project.
                let mut infos: Vec<_> =
                    matching.into_iter().map(|session| session.info()).collect();
                infos.sort_by(|first, second| {
                    first
                        .started_at
                        .total_cmp(&second.started_at)
                        .then_with(|| first.session_id.cmp(&second.session_id))
                });
                let budget = response_result_budget(request)?;
                if let Some(raw_offset) = request.offset {
                    paginate_session_list(infos, raw_offset, budget)
                } else {
                    fit_session_list(infos, budget)
                }
            }
            "agentHistory" => {
                let project = self.existing_project_path(
                    request
                        .project
                        .as_deref()
                        .ok_or_else(|| invalid("A project directory is required"))?,
                )?;
                let budget = response_result_budget(request)?;
                let conversations = self.history.list(&project);
                if let Some(raw_offset) = request.offset {
                    paginate_agent_history(conversations, raw_offset, budget)
                } else {
                    fit_agent_history(conversations, budget)
                }
            }
            "agentResume" | "agentFork" => {
                let project = project_path(
                    request
                        .project
                        .as_deref()
                        .ok_or_else(|| invalid("A project directory is required"))?,
                )?;
                let provider = request
                    .provider
                    .as_deref()
                    .ok_or_else(|| invalid("A provider is required"))?;
                let id = request
                    .conversation_id
                    .as_deref()
                    .ok_or_else(|| invalid("An exact provider conversation ID is required"))?;
                let record = self.history.find(&project, provider, id)?;
                let fork = request.kind == "agentFork";
                let live = |sessions: &HashMap<String, Arc<Session>>| {
                    if fork {
                        return Ok(None);
                    }
                    Ok(sessions
                        .values()
                        .map(|session| session.info())
                        .find(|info| {
                            info.project == project
                                && info.running
                                && info.conversation.as_ref() == Some(&record.identity)
                        }))
                };
                // A running conversation is reattached even if its provider has
                // since left PATH; only a new launch needs the executable.
                if let Some(info) = live(&self.sessions.lock().unwrap())? {
                    return session_info_value(request, info);
                }
                let (command, environment) = if fork {
                    record.identity.fork()?
                } else {
                    record.identity.resume()?
                };
                let mut create = Frame::new("create");
                create.project = Some(project.clone());
                create.working_directory = Some(record.identity.working_directory.clone());
                let session_id = new_id()?;
                create.session_id = Some(session_id.clone());
                create.command = Some(command);
                create.environment = Some(environment);
                create.environment_removals = crate::agent_history::configuration_keys(provider);
                if fork {
                    create.provider = Some(record.identity.provider.clone());
                    create.conversation_id = Some(record.identity.session_id.clone());
                }
                let reservation = if fork {
                    session_id
                } else {
                    format!("{provider}:{id}@{project}")
                };
                self.start_session(&create, reservation, live)
            }
            "create" => {
                let id = request
                    .session_id
                    .as_deref()
                    .ok_or_else(|| invalid("A session ID is required"))?
                    .to_ascii_lowercase();
                if !is_uuid(&id) {
                    return Err(invalid("Invalid session ID"));
                }
                let project = project_path(
                    request
                        .project
                        .as_deref()
                        .ok_or_else(|| invalid("A project directory is required"))?,
                )?;
                self.start_session(request, id.clone(), |sessions| {
                    let Some(info) = sessions.get(&id).map(|session| session.info()) else {
                        return Ok(None);
                    };
                    if info.project != project {
                        return Err(invalid("Session belongs to a different project"));
                    }
                    Ok(Some(info))
                })
            }
            "get" => session_info_value(request, self.session(request)?.info()),
            "processes" => {
                let info = self.session(request)?.info();
                if !info.running {
                    return Ok(json!([]));
                }
                Ok(json!(crate::processes::descendants(info.pid)?))
            }
            "terminate" => {
                let session = self.session(request)?;
                session.terminate();
                self.sessions
                    .lock()
                    .unwrap()
                    .remove(&session.info().session_id);
                Ok(json!({ "terminated": true }))
            }
            "shutdown" => {
                // Sessions spawn outside the session lock; wait until every one
                // reserved under it is listed, so none outlives the daemon.
                loop {
                    let sessions = self.sessions.lock().unwrap();
                    self.shutting_down.store(true, Ordering::Release);
                    if self.starting.lock().unwrap().is_empty() {
                        for session in sessions.values() {
                            session.terminate();
                        }
                        break;
                    }
                    drop(sessions);
                    thread::sleep(Duration::from_millis(10));
                }
                Ok(json!({ "stopped": true }))
            }
            _ => Err(invalid("Unknown remote request")),
        }
    }

    fn start_session(
        &self,
        request: &Frame,
        reservation: String,
        existing: impl Fn(&HashMap<String, Arc<Session>>) -> io::Result<Option<SessionInfo>>,
    ) -> io::Result<Value> {
        let evicted = {
            let mut sessions = self.sessions.lock().unwrap();
            // Share the reservation lock with shutdown so no shell starts after
            // its final termination scan and outlives the daemon.
            if self.shutting_down.load(Ordering::Acquire) {
                return Err(invalid("Remote server is shutting down"));
            }
            if let Some(info) = existing(&sessions)? {
                return session_info_value(request, info);
            }
            let mut starting = self.starting.lock().unwrap();
            if starting.contains_key(&reservation) {
                return Err(invalid("This remote session is still starting"));
            }
            let session_id = request
                .session_id
                .as_deref()
                .unwrap_or_default()
                .to_ascii_lowercase();
            starting.insert(reservation.clone(), session_id);
            match make_room(&mut sessions, starting.len()) {
                Some(evicted) => evicted,
                None => {
                    starting.remove(&reservation);
                    return Err(invalid(
                        "Remote session limit reached; end an unused session first",
                    ));
                }
            }
        };
        // Spawning waits for the child to enter its directory and exec, which can
        // stall on a slow filesystem; other clients must still reach their sessions.
        let session = Session::spawn(
            request,
            &self.state_path,
            self.history.clone(),
            self.bindings.clone(),
            Arc::downgrade(&self.sessions),
        );
        let mut sessions = self.sessions.lock().unwrap();
        self.starting.lock().unwrap().remove(&reservation);
        let session = match session {
            Ok(session) => session,
            Err(error) => {
                // The new session never existed: give the exited ones their slots back.
                for (id, session) in evicted {
                    if sessions.contains_key(&id) {
                        session.terminate();
                    } else {
                        session.restore_eviction();
                        sessions.insert(id, session);
                    }
                }
                return Err(error);
            }
        };
        // An exited shell may leave a child that ignored SIGHUP holding the PTY;
        // end it with the session instead of leaving it unreachable.
        for (_, session) in evicted {
            session.terminate();
        }
        let info = session.info();
        sessions.insert(info.session_id.clone(), session);
        // Its first Codex title may have been read before it was listed here.
        let snapshot: Vec<_> = sessions.values().cloned().collect();
        drop(sessions);
        self.bindings.reconcile(&snapshot);
        session_info_value(request, info)
    }

    /// An Agent can report SessionStart before its spawning session is listed;
    /// hold the hook until the spawn settles (within the hook's 3s deadline).
    fn wait_until_started(&self, request: &Frame) {
        let Some(id) = request.session_id.as_deref().map(str::to_ascii_lowercase) else {
            return;
        };
        let deadline = Instant::now() + Duration::from_secs(2);
        while Instant::now() < deadline
            && self
                .starting
                .lock()
                .unwrap()
                .values()
                .any(|starting| *starting == id)
        {
            thread::sleep(Duration::from_millis(10));
        }
    }

    fn existing_project_path(&self, path: &str) -> io::Result<String> {
        project_path(path).or_else(|error| {
            // Sessions and history outlive a moved or deleted directory. Only
            // their saved canonical spelling may bypass a missing path.
            if error.kind() == io::ErrorKind::NotFound
                && (self
                    .sessions
                    .lock()
                    .unwrap()
                    .values()
                    .any(|session| session.project() == path)
                    || self
                        .history
                        .projects()
                        .iter()
                        .any(|project| project == path))
            {
                Ok(path.into())
            } else {
                Err(error)
            }
        })
    }

    #[cfg(test)]
    pub fn session_arc(&self, id: &str) -> Arc<Session> {
        self.sessions.lock().unwrap()[&id.to_ascii_lowercase()].clone()
    }

    fn session(&self, request: &Frame) -> io::Result<Arc<Session>> {
        let project = self.existing_project_path(
            request
                .project
                .as_deref()
                .ok_or_else(|| invalid("A project directory is required"))?,
        )?;
        let id = request
            .session_id
            .as_deref()
            .ok_or_else(|| invalid("A session ID is required"))?
            .to_ascii_lowercase();
        let session = self
            .sessions
            .lock()
            .unwrap()
            .get(&id)
            .cloned()
            .ok_or_else(|| {
                invalid("Remote session is unavailable; create a new session explicitly")
            })?;
        if session.info().project != project {
            return Err(invalid("Session belongs to a different project"));
        }
        Ok(session)
    }
}

// Exited sessions keep their output for a later attachment only until their slot
// is needed: the oldest one that no client is viewing makes room first. The
// evicted sessions are returned so a failed spawn can restore them.
fn make_room(
    sessions: &mut HashMap<String, Arc<Session>>,
    starting: usize,
) -> Option<Vec<(String, Arc<Session>)>> {
    let mut evicted: Vec<(String, Arc<Session>)> = Vec::new();
    while sessions.len() + starting > MAX_SESSIONS {
        let mut candidates: Vec<_> = sessions
            .values()
            .map(|session| session.info())
            .filter(|info| !info.running && info.client_count == 0)
            .collect();
        candidates.sort_by(|first, second| first.started_at.total_cmp(&second.started_at));
        // An attach may register a client after the snapshot; try_evict rechecks.
        let Some(id) = candidates
            .into_iter()
            .map(|info| info.session_id)
            .find(|id| sessions[id].try_evict())
        else {
            for (_, session) in &evicted {
                session.restore_eviction();
            }
            sessions.extend(evicted);
            return None;
        };
        let session = sessions.remove(&id).unwrap();
        evicted.push((id, session));
    }
    Some(evicted)
}

fn write_response(stream: &mut Stream, request: &Frame, response: &Frame) -> io::Result<bool> {
    let bytes = serde_json::to_vec(response).map_err(invalid)?;
    if bytes.len() <= MAX_FRAME {
        stream.write_all(&(bytes.len() as u32).to_be_bytes())?;
        stream.write_all(&bytes)?;
        stream.flush()?;
        return Ok(true);
    }
    eprintln!(
        "zshell-server: response frame for '{}' exceeded {MAX_FRAME} bytes ({} bytes)",
        request.kind,
        bytes.len()
    );
    let mut error = Frame::failure(
        request,
        format!("Remote response for '{}' exceeds 256 KiB", request.kind),
    );
    if json_len(&error)? > MAX_FRAME {
        error.request_id = None;
    }
    write_frame(stream, &error)?;
    Ok(false)
}

fn session_info_value(request: &Frame, info: SessionInfo) -> io::Result<Value> {
    let budget = response_result_budget(request)?;
    let info = compact_session_info(info, budget)
        .ok_or_else(|| invalid("Remote session metadata exceeds 256 KiB"))?;
    Ok(json!(info))
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct CatalogPage<T> {
    items: Vec<T>,
    #[serde(skip_serializing_if = "Option::is_none")]
    next_offset: Option<u64>,
    total: usize,
}

fn finalize_catalog_page<T: Serialize>(
    page: CatalogPage<T>,
    budget: usize,
    too_large_message: &str,
) -> io::Result<Value> {
    let value = serde_json::to_value(page).map_err(invalid)?;
    if json_len(&value)? > budget {
        return Err(invalid(too_large_message));
    }
    Ok(value)
}

fn catalog_page_item_budget(
    budget: usize,
    total: usize,
    too_large_message: &str,
) -> io::Result<usize> {
    // Measure with Some(total) so the wrapper reserves enough bytes for any
    // nextOffset value (or none when the page reaches the end).
    let wrapper_overhead = json_len(&CatalogPage::<Value> {
        items: Vec::new(),
        next_offset: Some(total as u64),
        total,
    })?;
    budget
        .checked_sub(wrapper_overhead)
        .ok_or_else(|| invalid(too_large_message))
}

fn paginate_agent_history(
    conversations: Vec<Conversation>,
    raw_offset: u64,
    budget: usize,
) -> io::Result<Value> {
    let total = conversations.len();
    let offset = usize::try_from(raw_offset).unwrap_or(usize::MAX);
    if offset >= total {
        return finalize_catalog_page(
            CatalogPage::<Conversation> {
                items: Vec::new(),
                next_offset: None,
                total,
            },
            budget,
            "Agent conversation history exceeds 256 KiB",
        );
    }
    let item_budget =
        catalog_page_item_budget(budget, total, "Agent conversation history exceeds 256 KiB")?;
    let mut page = Vec::new();
    let mut used = 0usize;
    for conversation in conversations.into_iter().skip(offset) {
        let len = json_len(&conversation)?;
        let added = if page.is_empty() { len } else { len + 1 };
        if page.is_empty() && len > item_budget {
            return Err(invalid("Agent conversation history entry exceeds 256 KiB"));
        }
        if used.saturating_add(added) > item_budget {
            break;
        }
        used += added;
        page.push(conversation);
    }
    let next_index = offset + page.len();
    let next_offset = (next_index < total).then_some(next_index as u64);
    debug_assert!(next_offset.is_none_or(|next| next > raw_offset && !page.is_empty()));
    finalize_catalog_page(
        CatalogPage {
            items: page,
            next_offset,
            total,
        },
        budget,
        "Agent conversation history entry exceeds 256 KiB",
    )
}

fn paginate_session_list(
    infos: Vec<SessionInfo>,
    raw_offset: u64,
    budget: usize,
) -> io::Result<Value> {
    let total = infos.len();
    let offset = usize::try_from(raw_offset).unwrap_or(usize::MAX);
    if offset >= total {
        return finalize_catalog_page(
            CatalogPage::<SessionInfo> {
                items: Vec::new(),
                next_offset: None,
                total,
            },
            budget,
            "Session list exceeds 256 KiB",
        );
    }
    let item_budget = catalog_page_item_budget(budget, total, "Session list exceeds 256 KiB")?;
    let mut page = Vec::new();
    let mut used = 0usize;
    for info in infos.into_iter().skip(offset) {
        let len = json_len(&info)?;
        let added = if page.is_empty() { len } else { len + 1 };
        if page.is_empty() && len > item_budget {
            // Compact a single oversized session so pagination still advances.
            let compacted = compact_session_info(info, item_budget)
                .ok_or_else(|| invalid("Session entry exceeds 256 KiB"))?;
            page.push(compacted);
            break;
        }
        if used.saturating_add(added) > item_budget {
            break;
        }
        used += added;
        page.push(info);
    }
    let next_index = offset + page.len();
    let next_offset = (next_index < total).then_some(next_index as u64);
    debug_assert!(next_offset.is_none_or(|next| next > raw_offset && !page.is_empty()));
    finalize_catalog_page(
        CatalogPage {
            items: page,
            next_offset,
            total,
        },
        budget,
        "Session entry exceeds 256 KiB",
    )
}

fn fit_agent_history(conversations: Vec<Conversation>, budget: usize) -> io::Result<Value> {
    if json_len(&conversations)? <= budget {
        return Ok(json!(conversations));
    }
    let mut order: Vec<usize> = (0..conversations.len()).collect();
    order.sort_by(|&a, &b| {
        conversations[b]
            .updated_at
            .total_cmp(&conversations[a].updated_at)
            .then_with(|| a.cmp(&b))
    });
    let mut kept = Vec::new();
    let mut total = 2usize;
    for index in order {
        let len = json_len(&conversations[index])?;
        let added = if kept.is_empty() { len } else { len + 1 };
        if total + added > budget {
            break;
        }
        total += added;
        kept.push(index);
    }
    if kept.is_empty() && !conversations.is_empty() {
        return Err(invalid("Agent conversation history exceeds 256 KiB"));
    }
    kept.sort_unstable();
    eprintln!(
        "zshell-server: agentHistory truncated from {} to {} entries to fit {MAX_FRAME}-byte frame limit",
        conversations.len(),
        kept.len()
    );
    let result: Vec<_> = kept
        .into_iter()
        .map(|index| &conversations[index])
        .collect();
    Ok(json!(result))
}

fn fit_session_list(mut infos: Vec<SessionInfo>, budget: usize) -> io::Result<Value> {
    if json_len(&infos)? <= budget {
        return Ok(json!(infos));
    }
    // Keep every session visible by progressively dropping heavy optional
    // fields before resorting to subset truncation; attach fetches full state.
    for info in &mut infos {
        info.agent_status.records.clear();
    }
    if json_len(&infos)? <= budget {
        eprintln!(
            "zshell-server: compacted agentStatus.records for {} sessions in list response",
            infos.len()
        );
        return Ok(json!(infos));
    }
    for info in &mut infos {
        info.agent_status.message.clear();
        info.conversation = None;
        info.profile_context = Default::default();
    }
    if json_len(&infos)? <= budget {
        eprintln!(
            "zshell-server: compacted detail fields for {} sessions in list response",
            infos.len()
        );
        return Ok(json!(infos));
    }
    for info in &mut infos {
        info.command.truncate(1);
    }
    if json_len(&infos)? <= budget {
        return Ok(json!(infos));
    }
    for info in &mut infos {
        info.command.clear();
    }
    if json_len(&infos)? <= budget {
        return Ok(json!(infos));
    }
    let mut order: Vec<usize> = (0..infos.len()).collect();
    order.sort_by(|&a, &b| {
        (!infos[a].running)
            .cmp(&(!infos[b].running))
            .then_with(|| infos[b].started_at.total_cmp(&infos[a].started_at))
    });
    let mut kept = Vec::new();
    let mut total = 2usize;
    for index in order {
        let len = json_len(&infos[index])?;
        let added = if kept.is_empty() { len } else { len + 1 };
        if total + added > budget {
            continue;
        }
        total += added;
        kept.push(index);
    }
    if kept.is_empty() && !infos.is_empty() {
        return Err(invalid("Session list exceeds 256 KiB"));
    }
    kept.sort_unstable();
    eprintln!(
        "zshell-server: list truncated from {} to {} sessions to fit {MAX_FRAME}-byte frame limit",
        infos.len(),
        kept.len()
    );
    let result: Vec<_> = kept.into_iter().map(|index| &infos[index]).collect();
    Ok(json!(result))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::mpsc;

    #[test]
    fn classifies_transient_backoff_and_fatal_accept_errors() {
        for kind in [
            io::ErrorKind::Interrupted,
            io::ErrorKind::WouldBlock,
            io::ErrorKind::ConnectionAborted,
            io::ErrorKind::ConnectionReset,
        ] {
            assert_eq!(
                classify_accept_error(&io::Error::from(kind)),
                AcceptAction::Retry
            );
        }
        assert_eq!(
            classify_accept_error(&io::Error::from(io::ErrorKind::OutOfMemory)),
            AcceptAction::Backoff
        );
        for raw in [libc::EMFILE, libc::ENFILE, libc::ENOMEM, libc::ENOBUFS] {
            assert_eq!(
                classify_accept_error(&io::Error::from_raw_os_error(raw)),
                AcceptAction::Backoff
            );
        }
        assert_eq!(
            classify_accept_error(&io::Error::from_raw_os_error(libc::EBADF)),
            AcceptAction::Fatal
        );
    }

    #[test]
    fn tcp_accept_retries_transient_errors_and_caps_pre_auth_concurrency() {
        let root = std::env::temp_dir().join(format!("zshell-accept-test-{}", new_id().unwrap()));
        let daemon = Daemon::new(&root.join("state")).unwrap();
        let pre_auth = Arc::new(ConcurrencyLimit::new(MAX_PRE_AUTH_CONNECTIONS));
        let server = TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = server.local_addr().unwrap();

        let (entered_tx, entered_rx) = mpsc::channel();
        let (release_tx, release_rx) = mpsc::channel::<()>();
        let release_rx = Arc::new(Mutex::new(release_rx));
        let auth_active = Arc::new(AtomicUsize::new(0));
        let auth_peak = Arc::new(AtomicUsize::new(0));
        let auth_calls = Arc::new(AtomicUsize::new(0));
        let mut step = 0usize;
        let accept_daemon = daemon.clone();
        let accept_pre_auth = pre_auth.clone();
        let active_copy = auth_active.clone();
        let peak_copy = auth_peak.clone();
        let calls_copy = auth_calls.clone();
        let loop_thread = thread::spawn(move || {
            let mut client_streams = Vec::new();
            accept_tcp_loop(
                move || {
                    step += 1;
                    match step {
                        1 => Err(io::Error::from(io::ErrorKind::Interrupted)),
                        2 => Err(io::Error::from(io::ErrorKind::ConnectionAborted)),
                        3 => Err(io::Error::from_raw_os_error(libc::EMFILE)),
                        4..=15 => {
                            let client = std::net::TcpStream::connect(addr)?;
                            client_streams.push(client);
                            server.accept()
                        }
                        _ => Err(io::Error::from_raw_os_error(libc::EBADF)),
                    }
                },
                move |_| {
                    let current = active_copy.fetch_add(1, Ordering::AcqRel) + 1;
                    peak_copy.fetch_max(current, Ordering::AcqRel);
                    calls_copy.fetch_add(1, Ordering::AcqRel);
                    let _ = entered_tx.send(());
                    let _ = release_rx.lock().unwrap().recv();
                    active_copy.fetch_sub(1, Ordering::AcqRel);
                    Err(invalid("rejected"))
                },
                accept_daemon,
                accept_pre_auth,
                Duration::from_millis(5),
            );
        });

        for _ in 0..MAX_PRE_AUTH_CONNECTIONS {
            entered_rx.recv_timeout(Duration::from_secs(2)).unwrap();
        }
        assert!(
            entered_rx.recv_timeout(Duration::from_millis(150)).is_err(),
            "more than MAX_PRE_AUTH_CONNECTIONS entered authorize concurrently"
        );
        assert_eq!(auth_peak.load(Ordering::Acquire), MAX_PRE_AUTH_CONNECTIONS);
        assert_eq!(pre_auth.active(), MAX_PRE_AUTH_CONNECTIONS);
        drop(release_tx);
        loop_thread.join().unwrap();
        let deadline = Instant::now() + Duration::from_secs(2);
        while (pre_auth.active() != 0 || daemon.connections.active() != 0)
            && Instant::now() < deadline
        {
            thread::sleep(Duration::from_millis(10));
        }
        assert_eq!(pre_auth.active(), 0);
        assert_eq!(daemon.connections.active(), 0);
        assert!(auth_calls.load(Ordering::Acquire) <= 12);
        assert!(auth_calls.load(Ordering::Acquire) >= MAX_PRE_AUTH_CONNECTIONS);
        let _ = std::fs::remove_dir_all(root);
    }

    #[test]
    fn daemon_handle_drops_connections_beyond_global_limit() {
        let root = std::env::temp_dir().join(format!("zshell-conn-cap-{}", new_id().unwrap()));
        let daemon = Daemon::new(&root.join("state")).unwrap();
        let held: Vec<Permit> = (0..MAX_CONNECTIONS)
            .map(|_| daemon.connections.try_acquire().unwrap())
            .collect();
        assert!(daemon.connections.try_acquire().is_none());

        let (client, server) = std::os::unix::net::UnixStream::pair().unwrap();
        client
            .set_read_timeout(Some(Duration::from_secs(2)))
            .unwrap();
        assert!(daemon.handle(Stream::Unix(server)).is_ok());
        assert!(client_handshake(&mut Stream::Unix(client)).is_err());

        drop(held);
        assert_eq!(daemon.connections.active(), 0);
        let _ = std::fs::remove_dir_all(root);
    }
}
