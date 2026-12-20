extends SceneTree

const SHARE := preload("res://addons/gmorn_save/gmorn_save_json.gd")
const CLOUD := preload("res://addons/gmorn_save/gmorn_save_cloud.gd")
const STORE := preload("res://addons/gmorn_save/gmorn_save_store.gd")
const SIDECAR := "user://gmorn_save_cloud_verify.json"
const SAVE := "user://gmorn_save_cloud_verify.json.cloud.json"
const RECOVERY := "user://gmorn_save_cloud_recovery.json"
const IMAGE_SUCCESS := "user://gmorn_save_cloud_image_success.json.cloud.json"
const IMAGE_FAILURE := "user://gmorn_save_cloud_image_failure.json.cloud.json"
const IMAGE_URL := "https://drop.tsukumistudio.com/2026/09/23/0123456789abcdef0123456789abcdef.jpg"

class TestCloud extends CLOUD:
	var fixture: Image
	var capture_count := 0
	var image_requests: Array[PackedByteArray] = []
	var save_requests: Array[Dictionary] = []
	var persist_allowed := true
	var registrations := 0
	var acknowledgements: Array[int] = []

	func _ready() -> void:
		super._ready()
		upload_finished.connect(func(revision: int, success: bool) -> void:
			if success:
				acknowledgements.append(revision))

	func _request_registration(_endpoint: String) -> Error:
		registrations += 1
		return OK

	func _capture_viewport_image() -> Image:
		capture_count += 1
		return fixture

	func _request_screenshot_upload(endpoint: String, jpeg: PackedByteArray) -> Error:
		_request_kind = "screenshot"
		_request_endpoint = endpoint
		_request_sidecar_path = _sidecar_path
		_sent_revision = int(_state.pending.revision)
		image_requests.append(jpeg.duplicate())
		return OK

	func _request_save(_endpoint: String, _headers: PackedStringArray, body: String) -> Error:
		var json := JSON.new()
		assert(json.parse(body) == OK and json.data is Dictionary)
		save_requests.append(json.data)
		return OK

	func _persist() -> bool:
		return persist_allowed and super._persist()

func _initialize() -> void:
	var watchdog := create_timer(5.0)
	watchdog.timeout.connect(func() -> void:
		push_error("VERIFY TIMEOUT")
		quit(1))
	call_deferred("_run")

func _run() -> void:
	_clean()
	if not await _verify_pipe_output():
		return
	var cloud = CLOUD.new()
	root.add_child(cloud)
	ProjectSettings.set_setting("gmorn_save_cloud/project_id", "project")
	# Credentials and latest pending JSON survive a fresh Store instance.
	var sidecar = _open_store(SAVE)
	assert(sidecar.save({"project_id": "project", "registration_key": "a".repeat(64), "revision": 3,
		"pending": {"data": {"day": 17}, "revision": 3}}))
	var loaded = _open_store(SAVE).load_data({})
	assert(loaded.pending.data.day == 17 and loaded.registration_key.length() == 64)
	assert(cloud._load_sidecar(SIDECAR), "valid sidecar rejected after JSON round-trip")
	assert(cloud._state.pending.data.day == 17, "pending data did not survive reload")
	# A malformed sidecar must not be overwritten or treated as a new registration.
	var bad = FileAccess.open(SAVE, FileAccess.WRITE)
	bad.store_string("not-json")
	bad.close()
	cloud._loaded = false
	cloud._sidecar_path = ""
	assert(not cloud._load_sidecar(SIDECAR))
	assert(FileAccess.get_file_as_string(SAVE) == "not-json")
	DirAccess.remove_absolute(ProjectSettings.globalize_path(SAVE))
	var backup := FileAccess.open(SAVE + ".bak", FileAccess.WRITE)
	backup.store_string('{"project_id":"project","registration_key":"' + "b".repeat(64) + '","revision":4,"pending":{}}')
	backup.close()
	cloud._loaded = false
	cloud._sidecar_path = ""
	assert(not cloud._load_sidecar(SIDECAR), "created a new registration despite a recoverable backup")
	assert(not FileAccess.file_exists(SAVE), "wrote a new sidecar beside the backup")
	if not _verify_committed_recovery():
		return
	if not await _verify_screenshot_flow():
		return
	_verify_save_responses()
	_verify_json_consent()
	# 送信の最短間隔。未設定なら2秒の静かな間だけ、設定すると前の送信からその秒数を待つ。
	var paced = CLOUD.new()
	root.add_child(paced)
	assert(is_equal_approx(paced._seconds_until_next_send(), 2.0), "最短間隔の未設定で待ち方が変わった")
	ProjectSettings.set_setting("gmorn_save_cloud/min_interval_seconds", 10.0)
	assert(is_equal_approx(paced._seconds_until_next_send(), 2.0), "まだ送っていないのに待たされた")
	paced._last_save_started_msec = Time.get_ticks_msec()
	var wait: float = paced._seconds_until_next_send()
	if wait < 9.5 or wait > 10.0:
		push_error("前の送信から最短間隔を待たない: %s" % wait)
		quit(1)
		return
	paced._last_save_started_msec = Time.get_ticks_msec() - 60000
	assert(is_equal_approx(paced._seconds_until_next_send(), 2.0), "間隔を過ぎても待たされた")
	ProjectSettings.set_setting("gmorn_save_cloud/min_interval_seconds", null)
	paced.queue_free()
	_clean()
	print("GMORN SAVE CLOUD VERIFY: PASS")
	quit(0)

func _verify_committed_recovery() -> bool:
	OS.set_environment("GMORN_SAVE_CLOUD_TEST_OPT_IN", "1")
	ProjectSettings.set_setting("gmorn_save_cloud/endpoint", "https://save.example.invalid")
	var path := RECOVERY + ".cloud.json"
	var local := {"day": 2, "chapters": {"1": [5, 0.123456789123456]}}
	var cloud := _new_cloud()
	_prime_registered_cloud(cloud, path)
	cloud.free()
	assert(_open_store(RECOVERY).save(local))
	var committed: Dictionary = _open_store(RECOVERY).load_data({})

	# The process stopped after replacing the primary file and before queuing its data.
	cloud = _new_cloud()
	cloud.resume_committed(RECOVERY, committed)
	assert(cloud.save_requests.size() == 1 and cloud.save_requests[0].data == committed
		and int(cloud.save_requests[0].revision) == 2, "A stale queued revision overtook the newer local save")
	var sent: Dictionary = cloud.save_requests[0]
	cloud._on_request_completed(HTTPRequest.RESULT_TIMEOUT, 0, [], PackedByteArray())
	cloud.free()

	# A lost response must replay the same revision and body, even across a restart.
	cloud = _new_cloud()
	cloud.resume_committed(RECOVERY, committed)
	assert(cloud.save_requests == [sent], "Restart after a timeout changed the request")
	cloud._on_request_completed(HTTPRequest.RESULT_SUCCESS, 200, [], '{"revision":2}'.to_utf8_buffer())
	assert(cloud.acknowledgements.is_empty(), "An incomplete confirmation cleared the pending upload")
	cloud._send_pending()
	cloud.persist_allowed = false
	_ack(cloud, 2)
	assert(cloud.acknowledgements.is_empty(), "An acknowledgement was emitted before it reached disk")
	assert(int(cloud._state.pending.get("revision", 0)) == 2,
		"An unsaved acknowledgement discarded the retry in memory")
	assert(_open_store(path).load_data({}).pending == sent, "The pending upload disappeared from disk")
	cloud.persist_allowed = true
	cloud._send_pending()
	assert(cloud.save_requests[-1] == sent, "Retry after the acknowledgement write failed changed the payload")

	# A later save must stay queued while the older request completes.
	cloud.submit({"day": 3}, RECOVERY)
	_ack(cloud, 2)
	assert(cloud.acknowledgements == [2] and cloud._state.pending.data.day == 3,
		"Confirming an older request cleared a more recent save")
	cloud._send_pending()
	_ack(cloud, 3)
	assert(cloud.acknowledgements == [2, 3], "A persisted confirmation did not emit completion")
	cloud.free()

	cloud = _new_cloud()
	cloud.resume_committed(RECOVERY, {"day": 3.0})
	cloud.submit({"day": 3}, RECOVERY)
	assert(cloud.save_requests.is_empty() and cloud._state.pending.is_empty() and cloud._state.revision == 3,
		"An unchanged, acknowledged save was queued again")
	# If reserving fails, the next save can persist the queue when storage recovers.
	var next := {"day": 4, "nested": [0.123456789123456]}
	assert(_open_store(RECOVERY).save(next))
	cloud.persist_allowed = false
	cloud.submit(next, RECOVERY)
	assert(not cloud._retry.is_stopped() and cloud._state.revision == 4,
		"A failed queue write did not leave the save scheduled for retry")
	cloud.persist_allowed = true
	cloud.submit(next, RECOVERY)
	cloud._send_pending()
	assert(cloud.save_requests.size() == 1 and int(cloud.save_requests[0].revision) == 4,
		"The next save did not requeue the failed reservation at the same revision")
	_ack(cloud, 4)
	cloud.free()

	cloud = _new_cloud()
	cloud.resume_committed(RECOVERY, _open_store(RECOVERY).load_data({}))
	assert(cloud.save_requests.is_empty(), "Reading an acknowledged fractional value from disk queued it again")
	cloud.free()

	# The very first local save can be committed with no sidecar at all.
	_open_store(path).erase()
	cloud = _new_cloud()
	cloud.resume_committed(RECOVERY, committed)
	assert(cloud.registrations == 1 and _open_store(path).load_data({}).pending.data == committed,
		"The first local save was not persisted before registration")
	cloud.free()
	print("COMMITTED CLOUD RECOVERY VERIFY: PASS")
	return true

func _new_cloud() -> TestCloud:
	var cloud := TestCloud.new()
	root.add_child(cloud)
	return cloud

func _ack(cloud: TestCloud, revision: int) -> void:
	var response := JSON.stringify({"revision": revision, "save_id": cloud._state.save_id})
	cloud._on_request_completed(HTTPRequest.RESULT_SUCCESS, 200, [], response.to_utf8_buffer())

func _open_store(path: String) -> RefCounted:
	var store: RefCounted = STORE.new()
	store.path = path
	return store

func _verify_pipe_output() -> bool:
	var started := Time.get_ticks_msec()
	var child: Dictionary = OS.execute_with_pipe("/bin/sh", PackedStringArray([
		"-c", "sleep 0.05; printf 'header.payload.signature\\n'; printf diagnostic >&2"
	]), false)
	if child.is_empty() or Time.get_ticks_msec() - started > 500:
		push_error("execute_with_pipe did not start asynchronously")
		quit(1)
		return false
	var stdout: FileAccess = child.stdio
	var stderr: FileAccess = child.stderr
	var pid := int(child.pid)
	var output := PackedByteArray()
	var error_output := PackedByteArray()
	var deadline := Time.get_ticks_msec() + 2000
	while OS.is_process_running(pid) and Time.get_ticks_msec() < deadline:
		_read_pipe(stdout, output)
		_read_pipe(stderr, error_output)
		await process_frame
	_read_pipe(stdout, output)
	_read_pipe(stderr, error_output)
	var passed := not OS.is_process_running(pid) \
		and output.get_string_from_utf8().strip_edges() == "header.payload.signature" \
		and error_output.get_string_from_utf8() == "diagnostic"
	stdout.close()
	stderr.close()
	if not passed:
		push_error("execute_with_pipe did not expose stdout/stderr pipe output")
		quit(1)
		return false
	return true

func _read_pipe(pipe: FileAccess, output: PackedByteArray) -> void:
	while pipe.get_length() > 0:
		var chunk: PackedByteArray = pipe.get_buffer(mini(pipe.get_length(), 4096))
		if chunk.is_empty():
			break
		output.append_array(chunk)

func _verify_screenshot_flow() -> bool:
	OS.set_environment("GMORN_SAVE_CLOUD_TEST_OPT_IN", "1")
	ProjectSettings.set_setting("gmorn_save_cloud/endpoint", "https://save.example.invalid")
	var pixels := PackedByteArray()
	pixels.resize(800 * 600 * 3)
	var random := RandomNumberGenerator.new()
	random.seed = 731
	for index in pixels.size():
		pixels[index] = random.randi_range(0, 255)
	var image := Image.create_from_data(800, 600, false, Image.FORMAT_RGB8, pixels)
	var cloud := TestCloud.new()
	cloud.fixture = image
	root.add_child(cloud)
	var jpeg := cloud._encode_screenshot_jpeg(image)
	var decoded := Image.new()
	var encoded_ok := not jpeg.is_empty() and jpeg.size() <= 100 * 1024 \
		and decoded.load_jpg_from_buffer(jpeg) == OK and decoded.get_width() <= 640
	if not encoded_ok:
		push_error("JPEG encoder did not meet 640px / 100KiB limits")
		quit(1)
		return false
	var wide_image := Image.create(800, 600, false, Image.FORMAT_RGB8)
	wide_image.fill(Color(0.4, 0.5, 0.8))
	var wide_jpeg := cloud._encode_screenshot_jpeg(wide_image)
	var wide_decoded := Image.new()
	if wide_jpeg.size() > 100 * 1024 or wide_decoded.load_jpg_from_buffer(wide_jpeg) != OK \
		or wide_decoded.get_width() > 640:
		push_error("wide but compressible images must still respect the 640px limit")
		quit(1)
		return false
	if not cloud._valid_screenshot_url(IMAGE_URL) or cloud._valid_screenshot_url("https://evil.example/" + IMAGE_URL.get_file()):
		push_error("MornDrop URL validation did not enforce the exact origin")
		quit(1)
		return false
	_prime_registered_cloud(cloud, IMAGE_SUCCESS)
	cloud._send_pending()
	if cloud.image_requests.size() != 1:
		push_error("new screenshot was not uploaded")
		quit(1)
		return false
	# A newer local save during the image request must receive its own revision and data.
	cloud.submit({"day": 2}, IMAGE_SUCCESS.trim_suffix(".cloud.json"))
	cloud._request_kind = ""
	cloud._on_screenshot_completed(HTTPRequest.RESULT_SUCCESS, 201,
		("{\"url\":\"" + IMAGE_URL + "\"}").to_utf8_buffer(), "https://save.example.invalid")
	if cloud.save_requests.size() != 1 or cloud.save_requests[0].revision != 2 \
		or cloud.save_requests[0].data.day != 2 or cloud.save_requests[0].screenshot.url != IMAGE_URL \
		or not cloud._valid_screenshot_record(cloud.save_requests[0].screenshot):
		push_error("image response mixed the saved revision or metadata")
		quit(1)
		return false
	var sent_image: Dictionary = cloud.save_requests[0].screenshot.duplicate(true)
	cloud._request_kind = ""
	cloud._send_pending() # Retry must resend the same screenshot without another upload.
	if cloud.image_requests.size() != 1 or cloud.save_requests.size() != 2 \
		or cloud.save_requests[1].screenshot != sent_image:
		push_error("same-revision retry changed the screenshot")
		quit(1)
		return false
	# A new save less than 120 seconds later reuses the latest image.
	cloud._request_kind = ""
	cloud.submit({"day": 3}, IMAGE_SUCCESS.trim_suffix(".cloud.json"))
	cloud._send_pending()
	if cloud.image_requests.size() != 1 or cloud.capture_count != 1 \
		or cloud.save_requests[2].screenshot != sent_image:
		push_error("120-second cadence did not reuse the latest image")
		quit(1)
		return false
	# A failed image upload still produces a JSON save with screenshot=null, then no image-only retry.
	var failed := TestCloud.new()
	failed.fixture = image
	root.add_child(failed)
	_prime_registered_cloud(failed, IMAGE_FAILURE)
	failed._send_pending()
	if failed.image_requests.size() != 1:
		push_error("failure fixture did not start its image attempt")
		quit(1)
		return false
	failed._request_kind = ""
	failed._on_screenshot_completed(HTTPRequest.RESULT_TIMEOUT, 0, PackedByteArray(), "https://save.example.invalid")
	if failed.save_requests.size() != 1 or failed.save_requests[0].screenshot != null:
		push_error("failed image did not continue with screenshot=null JSON")
		quit(1)
		return false
	failed._request_kind = ""
	failed.submit({"day": 2}, IMAGE_FAILURE.trim_suffix(".cloud.json"))
	failed._send_pending()
	if failed.image_requests.size() != 1 or failed.save_requests.size() != 2 or failed.save_requests[1].screenshot != null:
		push_error("failed image was retried before the 120-second limit")
		quit(1)
		return false
	# Persistence failure must block the JSON request; the same pending data sends after storage recovers.
	var blocked := TestCloud.new()
	root.add_child(blocked)
	_prime_registered_cloud(blocked, IMAGE_FAILURE + ".blocked")
	blocked.persist_allowed = false
	blocked._send_save("https://save.example.invalid")
	if not blocked.save_requests.is_empty():
		push_error("JSON request started despite sidecar persistence failure")
		quit(1)
		return false
	blocked.persist_allowed = true
	blocked._send_save("https://save.example.invalid")
	if blocked.save_requests.size() != 1:
		push_error("pending JSON did not resume after sidecar persistence recovered")
		quit(1)
		return false
	for test_cloud: TestCloud in [cloud, failed, blocked]:
		test_cloud._retry.stop()
		test_cloud.queue_free()
	print("SCREENSHOT JSON FLOW VERIFY: PASS")
	return true

func _verify_save_responses() -> void:
	var cloud := CLOUD.new()
	var share := SHARE.new()
	var response := {"save_id": "save", "user_id": "owner", "revision": 2}
	for client in [cloud, share]:
		client._state = {"save_id": "save", "user_id": "owner"}
		client._sent_revision = 2
		assert(client._matches_save(response))
		assert(not client._matches_save(response.merged({"save_id": "other"}, true)))
		for invalid in [0, 2.5, "2", null]:
			assert(not client._matches_save(response.merged({"revision": invalid}, true)))
	# Only POST uses the server's history revision.
	response.revision = 7
	assert(not cloud._matches_save(response))
	assert(share._matches_save(response))
	response.user_id = "other"
	assert(not share._matches_save(response))
	cloud.free()
	share.free()
	print("SAVE RESPONSE VERIFY: PASS")

func _verify_json_consent() -> void:
	var listener := TCPServer.new()
	assert(listener.listen(0, "127.0.0.1") == OK)
	var endpoint := "http://127.0.0.1:%d" % listener.get_local_port()
	var cloud := SHARE.new()
	root.add_child(cloud)
	assert(not cloud.configure("bad/project", endpoint))
	assert(not cloud.configure("demo", "http://example.invalid"))
	assert(cloud.configure("demo", endpoint))
	cloud.resume_committed(cloud._path, {"local_only": true})
	cloud.submit_json({"skip": true})
	assert(not cloud.saves_enabled() and cloud._state.is_empty() and cloud._retry.is_stopped())
	assert(not listener.is_connection_available())
	assert(cloud.change_consent(true))
	cloud.resume_committed(cloud._path, {"local_only": true})
	assert(cloud._state.pending.is_empty() and cloud._request_kind.is_empty())
	cloud.submit_json("x".repeat(256 * 1024))
	assert(cloud._state.pending.is_empty())
	cloud.submit_json([null, false, 9223372036854775807])
	var path := cloud._sidecar_path
	cloud.free()
	var wrong := SHARE.new()
	root.add_child(wrong)
	assert(not wrong.configure("demo", "https://example.invalid") and wrong.blocked)
	wrong.free()
	var resumed := SHARE.new()
	root.add_child(resumed)
	assert(resumed.configure("demo", endpoint) and resumed.saves_enabled())
	assert(resumed._request_kind == "register" and resumed._http.max_redirects == 0)
	var body := resumed._payload(resumed._state.pending.data.json, "user")
	assert(body == '{"project_id":"demo","user_id":"user","data":[null,false,9223372036854775807]}')
	assert(resumed._request_screenshot_upload(endpoint, PackedByteArray()) == ERR_UNAVAILABLE)
	assert(resumed.change_consent(false))
	assert(resumed._state.pending.is_empty() and resumed._request_kind == "erase")
	assert(not resumed.change_consent(true))
	resumed.free()
	var retry := SHARE.new()
	root.add_child(retry)
	assert(retry.configure("demo", endpoint) and retry.erasing() and not retry.saves_enabled())
	assert(retry._request_kind == "erase" and retry._state.pending.is_empty())
	retry.free()
	listener.stop()
	assert(_open_store(path).erase() == OK)
	print("PRIVATE JSON CONSENT VERIFY: PASS")

func _prime_registered_cloud(cloud: TestCloud, path: String) -> void:
	cloud._sidecar_path = path
	cloud._loaded = true
	cloud._state = {
		"project_id": "project", "registration_key": "a".repeat(64),
		"user_id": "123e4567-e89b-12d3-a456-426614174001",
		"save_id": "123e4567-e89b-12d3-a456-426614174000", "write_token": "b".repeat(64),
		"revision": 1, "pending": {"data": {"day": 1}, "revision": 1}
	}
	assert(cloud._persist())

func _clean() -> void:
	_open_store(RECOVERY).erase()
	_open_store(RECOVERY + ".cloud.json").erase()
	for path in [SAVE, SAVE + ".bak", SAVE + ".tmp", IMAGE_SUCCESS, IMAGE_SUCCESS + ".bak", IMAGE_SUCCESS + ".tmp", IMAGE_FAILURE, IMAGE_FAILURE + ".bak", IMAGE_FAILURE + ".tmp", IMAGE_FAILURE + ".blocked"]:
		if FileAccess.file_exists(path):
			DirAccess.remove_absolute(ProjectSettings.globalize_path(path))
