extends "gmorn_save_cloud.gd"
## Opt-in uploads. Keep consent, credentials and pending erasure together per origin and project.

signal consent_changed

var blocked := false

var _origin := ""
var _project := ""
var _path := ""


func _ready() -> void:
	super._ready()
	_http.max_redirects = 0


func _endpoint() -> String:
	return _origin


func _project_id() -> String:
	return _project


func _configure(project: String, origin: String, save_path: String) -> bool:
	if not is_node_ready() or not _path.is_empty() or save_path.is_empty():
		return false
	if not RegEx.create_from_string("^[A-Za-z0-9_-]{1,64}$").search(project):
		return false
	if not RegEx.create_from_string("^https://[A-Za-z0-9.-]+(:[0-9]+)?$").search(origin) \
			and not RegEx.create_from_string("^http://127[.]0[.]0[.]1:[0-9]+$").search(origin):
		return false
	_origin = origin
	_project = project
	if not _enabled():
		return false
	_path = save_path
	# 空き容量不足などで同意を保存できなかったときは、退避した登録で削除だけを再開する。
	var withdrawal := _path + "-withdrawn"
	var recovering := FileAccess.file_exists(withdrawal + SIDECAR_SUFFIX)
	if recovering or FileAccess.file_exists(_path + SIDECAR_SUFFIX):
		if not _load_sidecar(withdrawal if recovering else _path) or _state.get("origin") != _origin:
			blocked = true
			return true
		if recovering:
			_state.erasing = true
			_state.pending = {}
		_send_pending()
	return true


func saves_enabled() -> bool:
	return not blocked and _state.get("allow_save") == true and not erasing()


func images_enabled() -> bool:
	return saves_enabled() and _state.get("allow_image") == true


func erasing() -> bool:
	return _state.get("erasing") == true


func _change_consent(saves: bool, images: bool) -> bool:
	if blocked or erasing() or _path.is_empty():
		return false
	images = saves and images
	if saves == saves_enabled() and images == images_enabled():
		return true
	if not _load_sidecar(_path):
		blocked = true
		return false
	var withdrawing := not saves or (images_enabled() and not images)
	if withdrawing:
		_stop_uploads()
	_state.origin = _origin
	_state.allow_save = saves
	_state.allow_image = images
	_state.erasing = not saves
	if not _persist():
		if not saves and DirAccess.rename_absolute(ProjectSettings.globalize_path(_sidecar_path),
				ProjectSettings.globalize_path(_path + "-withdrawn" + SIDECAR_SUFFIX)) == OK:
			_remove_backup()
			_sidecar_path = _path + "-withdrawn" + SIDECAR_SUFFIX
		else:
			_stop_uploads()
			blocked = true
			return false
	# 撤回前の再送待ちを控えにも残さない。
	_remove_backup()
	consent_changed.emit()
	if erasing():
		_send_pending()
	return true


func _remove_backup() -> void:
	var path := _sidecar_path + ".bak"
	if FileAccess.file_exists(path):
		DirAccess.remove_absolute(ProjectSettings.globalize_path(path))


func _stop_uploads() -> void:
	_retry.stop()
	_http.cancel_request()
	_request_kind = ""
	_state.pending = {}


func submit(data: Dictionary, save_path: String) -> void:
	if saves_enabled() and save_path == _path:
		super.submit(data, save_path)


func resume(save_path: String) -> void:
	if saves_enabled() and save_path == _path:
		super.resume(save_path)


# Only explicitly selected fields can be uploaded. Never queue the full local save.
func resume_committed(save_path: String, _data: Dictionary) -> void:
	resume(save_path)


func _send_pending() -> void:
	if blocked or not _enabled() or not _request_kind.is_empty():
		return
	if erasing():
		_request_kind = "erase"
		var body := JSON.stringify({"project_id": _project, "registration_key": _state.registration_key})
		if _http.request(_origin + "/v1/users", ["Content-Type: application/json"], HTTPClient.METHOD_DELETE, body) != OK:
			_retry_later()
		return
	if not saves_enabled() or _state.pending.is_empty():
		return
	# GMornSaveCloud の公開画像アップロードと前回画像の引き継ぎを使わない。
	_state.pending.screenshot = null
	super._send_pending()


# 親クラスの実装が変わっても、公開用の送信先には接続しない。
func _request_screenshot_upload(_endpoint_url: String, _jpeg: PackedByteArray) -> Error:
	return ERR_UNAVAILABLE


func _on_request_completed(result: int, code: int, headers: PackedStringArray, body: PackedByteArray) -> void:
	if _request_kind == "erase":
		var json := JSON.new()
		if result != HTTPRequest.RESULT_SUCCESS or code != 200 or json.parse(body.get_string_from_utf8()) != OK \
				or not json.data is Dictionary or json.data.get("erased") != true:
			_retry_later()
			return
		if _open_store(_sidecar_path).erase() != OK:
			_retry_later()
			return
		_request_kind = ""
		_loaded = false
		_state = {}
		_retry_seconds = 1.0
		consent_changed.emit()
		return
	if not saves_enabled() or _request_kind.is_empty():
		return
	super._on_request_completed(result, code, headers, body)
