extends SceneTree

## 書きかけで落ちた・中身が切れた・本体だけ消えた、の各場合に何が残るかを保証する。

class UnreadableFinalStore extends "res://addons/gmorn_save/gmorn_save_store.gd":
	var reject_final := false
	func is_readable(target: String) -> bool:
		if reject_final and target == path and not FileAccess.file_exists(temporary_path()):
			return false
		return super.is_readable(target)

const SAVE_PATH := "res://addons/gmorn_save/gmorn_save.gd"
const PROBE_DIRECTORY := "user://gmorn_save_verify"
const PROBE_PATH := PROBE_DIRECTORY + "/save.json"

func _initialize() -> void:
	call_deferred("_run")

func _run() -> void:
	var service_script: GDScript = load(SAVE_PATH)
	var service: Node = service_script.new()
	root.add_child(service)
	await process_frame

	_clean()
	var store: RefCounted = service.open(PROBE_PATH)

	# 何も無いところから始めると、既定値がそのまま返る。
	var loaded: Dictionary = store.load_data(_defaults())
	assert(store.last_outcome == store.Outcome.MISSING,
		"初回が %d" % store.last_outcome)
	assert(int(loaded["money"]) == 0, "初回の所持金が %s" % loaded["money"])

	# 書いて読み直すと同じ内容が返る。
	loaded["money"] = 123456
	loaded["day"] = 17
	assert(store.save(loaded), "書き出せない")
	var reloaded: Dictionary = store.load_data(_defaults())
	assert(store.last_outcome == store.Outcome.LOADED, "本体から読めていない")
	assert(int(reloaded["money"]) == 123456, "所持金が %s" % reloaded["money"])
	assert(int(reloaded["day"]) == 17, "日数が %s" % reloaded["day"])

	# 項目を増やしても古い保存が読める。
	var extended := _defaults()
	extended["new_thing"] = "既定"
	var merged: Dictionary = store.load_data(extended)
	assert(String(merged["new_thing"]) == "既定", "増やした項目が埋まらない")
	assert(int(merged["money"]) == 123456, "増やしたら前の内容が消えた")

	# 渡した既定値の辞書は汚さない。
	assert(int(extended["money"]) == 0, "渡した既定値が書き換わっている")

	# 2回目の書き出しで控えができる。
	merged["money"] = 999
	assert(store.save(merged), "2回目を書き出せない")
	assert(FileAccess.file_exists(store.backup_path()), "控えができていない")

	# 本体が途中で切れていても控えから戻る。
	var whole := FileAccess.get_file_as_string(PROBE_PATH)
	var broken := FileAccess.open(PROBE_PATH, FileAccess.WRITE)
	broken.store_string(whole.substr(0, int(whole.length() * 0.6)))
	broken.close()
	assert(not store.is_readable(PROBE_PATH), "切ったのに読めると言っている")
	var restored: Dictionary = store.load_data(_defaults())
	assert(store.last_outcome == store.Outcome.RESTORED_FROM_BACKUP,
		"控えから戻していない: %d" % store.last_outcome)
	# 控えは1つ前の内容。失うのは直前の1回ぶんだけ。
	assert(int(restored["money"]) == 123456,
		"控えの中身が %s" % restored["money"])

	# 壊れた本体で控えを上書きしない。
	var backup_before := FileAccess.get_file_as_string(store.backup_path())
	store.save(restored)
	var backup_after := FileAccess.get_file_as_string(store.backup_path())
	assert(backup_before == backup_after or store.is_readable(store.backup_path()),
		"控えが読めない形になった")

	# 本体だけ消えても控えから戻る。
	DirAccess.remove_absolute(ProjectSettings.globalize_path(PROBE_PATH))
	var from_backup: Dictionary = store.load_data(_defaults())
	assert(store.last_outcome == store.Outcome.RESTORED_FROM_BACKUP,
		"本体が消えたときに控えを見ていない")
	assert(int(from_backup["money"]) > 0, "控えから戻せていない")

	# 本体も控えも壊れていたら、無いのではなく読めないと言う。
	for target: String in [PROBE_PATH, store.backup_path()]:
		var junk := FileAccess.open(target, FileAccess.WRITE)
		junk.store_string("これはJSONではない")
		junk.close()
	store.load_data(_defaults())
	assert(store.last_outcome == store.Outcome.UNREADABLE,
		"壊れているのに %d と言っている" % store.last_outcome)

	# 消すと控えも書きかけも消える。
	store.save(_defaults())
	assert(store.erase() == OK, "消せない")
	assert(not FileAccess.file_exists(PROBE_PATH), "本体が残っている")
	assert(not FileAccess.file_exists(store.backup_path()), "控えが残っている")
	assert(not FileAccess.file_exists(store.temporary_path()), "書きかけが残っている")

	# 書き出しを切ってあれば、置き場に何も作らない。
	store.enabled = false
	assert(not store.save(_defaults()), "切ってあるのに書き出した")
	assert(not FileAccess.file_exists(PROBE_PATH), "切ってあるのにファイルができた")
	# 読み取りは止めない。
	store.load_data(_defaults())
	assert(store.last_outcome == store.Outcome.MISSING, "読み取りまで止まっている")

	_clean()
	print("結果=%d 控え=%s" % [store.last_outcome, store.backup_path()])
	var final_store := UnreadableFinalStore.new()
	final_store.path = PROBE_PATH
	assert(final_store.save({"money": 314}))
	final_store.reject_final = true
	assert(not final_store.save({"money": 999}), "差替え後の破損を成功扱いした")
	assert(JSON.parse_string(FileAccess.get_file_as_string(PROBE_PATH)).money == 314,
		"差替え後の検査失敗で前の保存を失った")
	_clean()
	var guarded: RefCounted = service.open(PROBE_PATH)
	assert(guarded.save({"money": 100}))
	assert(guarded.save({"money": 200}))
	var validate := func(data: Dictionary) -> bool: return data.get("money", 0) > 0
	assert(not guarded.save_validated({"money": -1}, validate), "形式検証で拒否した値が書けた")
	assert(guarded.load_data({}).money == 200, "形式検証の失敗で本体が変わった")
	var staging: String = guarded.backup_path() + ".tmp"
	assert(DirAccess.make_dir_absolute(staging) == OK)
	assert(not guarded.save_validated({"money": 300}, validate), "控えを安全に更新できないのに本体が書けた")
	assert(guarded.load_data({}).money == 200, "控えの更新失敗で本体が変わった")
	assert(JSON.parse_string(FileAccess.get_file_as_string(guarded.backup_path())).money == 100,
		"控えの更新失敗で元の控えが変わった")
	assert(DirAccess.remove_absolute(staging) == OK)
	assert(guarded.save_validated({"money": 300}, validate), "控えの問題を解消した後も書けない")
	_clean()
	var custom: RefCounted = service.open(PROBE_PATH)
	custom.backup_suffix = ".tmp.previous"
	assert(custom.save({"money": 100}) and custom.save({"money": 200}) and custom.save({"money": 300}),
		"控えの接尾辞が退避先の既定名と同じときに保存できない")
	assert(custom.load_data({}).money == 300, "接尾辞を変えると最新の本体を読めない")
	assert(JSON.parse_string(FileAccess.get_file_as_string(custom.backup_path())).money == 200,
		"接尾辞を変えると一世代前の控えが消える")
	var original_backup := FileAccess.get_file_as_bytes(custom.backup_path())
	assert(DirAccess.make_dir_absolute(custom.temporary_path()) == OK)
	assert(not custom.save({"money": 400}), "一時ファイルの書き込み失敗を成功と扱った")
	assert(FileAccess.file_exists(custom.backup_path()), "接尾辞が衝突すると書き込み失敗で控えが消える")
	assert(FileAccess.get_file_as_bytes(custom.backup_path()) == original_backup,
		"接尾辞が衝突すると書き込み失敗で控えが変わる")
	assert(DirAccess.remove_absolute(custom.temporary_path()) == OK)
	assert(custom.erase() == OK and not FileAccess.file_exists(custom.backup_path()),
		"接尾辞を変えた控えの削除ができない")
	var slots = load("res://addons/gmorn_save/gmorn_save_snapshots.gd").new()
	slots.save_path = PROBE_PATH
	assert(slots.create_snapshot("確認用", {"money": 42, "day": 8}).is_empty())
	assert(slots.names() == PackedStringArray(["確認用"]))
	assert(not slots.create_snapshot("確認用", {"money": 0}).is_empty())
	assert(not slots.create_snapshot("../別の場所", {}).is_empty())
	assert(slots.create_snapshot("削除用", {"money": 5}).is_empty())
	assert(slots.delete_snapshot("削除用").is_empty())
	assert(slots.names() == PackedStringArray(["確認用"]))
	assert(not slots.delete_snapshot("../save").is_empty())
	assert(slots.restore_snapshot("確認用").is_empty())
	assert(store.load_data({}).money == 42)
	FileAccess.open(slots.directory().path_join("破損.json"), FileAccess.WRITE).store_string("[]")
	assert(not slots.restore_snapshot("破損").is_empty())
	assert(store.load_data({}).money == 42)
	for file: String in DirAccess.get_files_at(slots.directory()):
		DirAccess.remove_absolute(slots.directory().path_join(file))
	DirAccess.remove_absolute(slots.directory())
	_clean()
	print("GMORN SAVE VERIFY: PASS")
	quit(0)

static func _defaults() -> Dictionary:
	return {
		"money": 0,
		"day": 1,
		"upgrades": [0, 0, 0],
	}

func _clean() -> void:
	for name: String in ["save.json", "save.json.bak", "save.json.tmp"]:
		var target := PROBE_DIRECTORY.path_join(name)
		if FileAccess.file_exists(target):
			DirAccess.remove_absolute(ProjectSettings.globalize_path(target))
	DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(PROBE_DIRECTORY))
