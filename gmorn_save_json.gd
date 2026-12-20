extends "gmorn_save_private.gd"
## Send only the JSON selected by the game. Never read the local save or capture the screen.


func configure(project: String, origin: String) -> bool:
	return _configure(project, origin.trim_suffix("/"), "user://share-" + project) and not blocked


func change_consent(allowed: bool) -> bool:
	return _change_consent(allowed, false)


func submit_json(value: Variant) -> void:
	if not saves_enabled():
		return
	# Keep the encoded value across restarts. Godot parses JSON numbers as floats.
	var encoded := JSON.stringify(value, "", false, true)
	if _payload(encoded, "0".repeat(36)).to_utf8_buffer().size() > 256 * 1024:
		status_changed.emit("送信するセーブが256 KiBを超えています")
		return
	super.submit({"json": encoded}, _path)


func submit(data: Dictionary, save_path: String) -> void:
	if save_path == _path:
		submit_json(data)


func _valid_sidecar(value: Dictionary) -> bool:
	if not super._valid_sidecar(value) or value.get("allow_image") == true:
		return false
	if value.pending.is_empty():
		return true
	var encoded: Variant = value.pending.data.get("json")
	return encoded is String and JSON.new().parse(encoded) == OK


func _payload(encoded: String, user_id: String) -> String:
	return '{"project_id":%s,"user_id":%s,"data":%s}' % [JSON.stringify(_project), JSON.stringify(user_id), encoded]


func _request_save(endpoint: String, headers: PackedStringArray, _body: String) -> Error:
	var body := _payload(_state.pending.data.json, _state.user_id)
	return _http.request(endpoint + "/v1/saves", headers, HTTPClient.METHOD_POST, body)


func _matches_save(response: Dictionary) -> bool:
	# The server assigns the history revision. _sent_revision identifies the pending local update.
	var revision: Variant = response.get("revision")
	return _is_integer_number(revision) and revision > 0 \
			and response.get("save_id") == _state.save_id and response.get("user_id") == _state.user_id
