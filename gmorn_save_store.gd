@tool
extends RefCounted

## 書き込み中の中断で本体を壊さないよう、検証済みの `.tmp` と差し替え、`.bak` を残す。
## 読み込みは本体 → 控え → 既定値の順。

enum Outcome {
	LOADED,
	## 呼ぶ側は書き戻して本体を作り直す。
	RESTORED_FROM_BACKUP,
	## 旧版からの引き継ぎを試すならここだけ。
	MISSING,
	## あるのに読めない。引き継ぎは試さない（本体が消えただけの人の進行を上書きする）。
	UNREADABLE,
}

signal restored_from_backup(backup_path: String)
## 本体は前回の内容のまま残っている。
signal save_failed(path: String)

var path := ""
## false でも読み取りは止めない。
var enabled := true
var backup_suffix := ".bak"
var temporary_suffix := ".tmp"

static var _write_lock := Mutex.new()
static var _active_paths := {}

var last_outcome: Outcome = Outcome.MISSING

func backup_path() -> String:
	return path + backup_suffix

func temporary_path() -> String:
	return path + temporary_suffix

## 既定値の上に読めた内容を重ねて返す。`defaults` は毎回作り直したものを渡す。
## 使い回すと、返した辞書へ書き込んだ内容が次の呼び出しの既定値になる。
func load_data(defaults: Dictionary) -> Dictionary:
	var data := defaults.duplicate(true)
	if _apply_file(path, data) or _apply_file(_displaced_path(path), data):
		last_outcome = Outcome.LOADED
		_fill_missing(data, defaults)
		return data
	# 差し替え中の中断や同期で本体だけ消える場合も、控えから戻す。
	if _apply_file(_backup_temporary_path(), data) or _apply_file(backup_path(), data) \
			or _apply_file(_displaced_path(backup_path()), data):
		last_outcome = Outcome.RESTORED_FROM_BACKUP
		_fill_missing(data, defaults)
		push_warning("保存を読めなかったため控えから戻しました: %s" % backup_path())
		restored_from_backup.emit(backup_path())
		return data
	# 無いのか読めないのかを区別する。呼ぶ側は無いときだけ旧版からの引き継ぎを試す。
	if not [path, _displaced_path(path), backup_path(), _displaced_path(backup_path()), _backup_temporary_path()].any(FileAccess.file_exists):
		last_outcome = Outcome.MISSING
	else:
		last_outcome = Outcome.UNREADABLE
		push_warning("保存を読めなかったため既定値で始めます: %s" % path)
	_fill_missing(data, defaults)
	return data

func save(data: Dictionary) -> bool:
	return _save(data, Callable())

## 検証はJSONを読み戻した辞書に対して行う。既存の保存や控えの読み取り条件には使わない。
func save_validated(data: Dictionary, validate: Callable) -> bool:
	if not validate.is_valid():
		return false
	return _save(data, validate)

func _save(data: Dictionary, validate: Callable) -> bool:
	if not enabled or path.is_empty():
		return false
	var absolute := ProjectSettings.globalize_path(path).simplify_path()
	if not _begin_write(absolute):
		save_failed.emit(path)
		return false
	var success := _save_locked(data, validate)
	_end_write(absolute)
	if not success:
		save_failed.emit(path)
	return success

static func _begin_write(target: String) -> bool:
	_write_lock.lock()
	var available := not _active_paths.has(target)
	if available:
		_active_paths[target] = true
	_write_lock.unlock()
	return available

static func _end_write(target: String) -> void:
	_write_lock.lock()
	_active_paths.erase(target)
	_write_lock.unlock()

func _save_locked(data: Dictionary, validate: Callable) -> bool:
	if backup_suffix.is_empty() or temporary_suffix.is_empty() or backup_suffix.nocasecmp_to(temporary_suffix) == 0:
		return false
	if DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(path.get_base_dir())) != OK:
		return false
	if not _restore_displaced(path) or not _restore_displaced(backup_path()):
		return false
	var temporary := temporary_path()
	if _write_temporary(temporary, JSON.stringify(data, "\t")) != OK or not _accepts(temporary, validate):
		_remove_file(temporary)
		return false

	# 壊れた本体で控えを上書きすると、戻す先が無くなる。
	var had_previous := FileAccess.file_exists(path) and is_readable(path)
	var staging := _backup_temporary_path()
	if had_previous and not _stage_backup(staging):
		_remove_file(temporary)
		return false
	if _replace(temporary, path) != OK:
		_remove_file(temporary)
		if had_previous:
			_remove_file(staging)
		return false
	if not _accepts(path, validate) or (had_previous and _replace(staging, backup_path()) != OK):
		if had_previous:
			# 控えは最後に差し替えるので、失敗時は旧本体だけを元に戻す。
			if _replace(staging, path) != OK:
				push_warning("保存の差し戻しに失敗したため、差し替え前の本体を一時ファイルに残しました")
		else:
			_remove_file(path)
		return false
	return true

func _write_temporary(target: String, contents: String) -> Error:
	var file := FileAccess.open(target, FileAccess.WRITE)
	if file == null:
		return FileAccess.get_open_error()
	var written := file.store_string(contents)
	file.flush()
	var error := file.get_error()
	file.close()
	return ERR_FILE_CANT_WRITE if not written and error == OK else error

func _displaced_path(target: String) -> String:
	# 控えの接尾辞は変更できるため、既存の名前と重なる退避先を避ける。
	var suffix := temporary_suffix + ".previous"
	var reserved := [backup_suffix.to_lower(), temporary_suffix.to_lower(),
		(backup_suffix + temporary_suffix).to_lower()]
	while suffix.to_lower() in reserved:
		suffix += ".previous"
	return target + suffix

func _restore_displaced(target: String) -> bool:
	var displaced := _displaced_path(target)
	if not FileAccess.file_exists(displaced):
		return true
	if FileAccess.file_exists(target):
		return DirAccess.remove_absolute(ProjectSettings.globalize_path(displaced)) == OK
	return _rename(displaced, target) == OK

func _replace(source: String, destination: String) -> Error:
	# Windows の rename は既存の宛先を削除してから移動する。退避先を持たせ、
	# 宛先が空く間に終了しても、次の読み込みで差し替え前の内容を拾えるようにする。
	var displaced := _displaced_path(destination)
	if FileAccess.file_exists(destination):
		var displace_error := _rename(destination, displaced)
		if displace_error != OK:
			return displace_error
	var error := _rename(source, destination)
	if error == OK:
		_remove_file(displaced)
	elif not _restore_displaced(destination):
		push_warning("ファイルの差し戻しに失敗したため、差し替え前の内容を退避先に残しました")
	return error

func _rename(source: String, destination: String) -> Error:
	return DirAccess.rename_absolute(
		ProjectSettings.globalize_path(source), ProjectSettings.globalize_path(destination))

func _remove_file(target: String) -> void:
	if FileAccess.file_exists(target):
		DirAccess.remove_absolute(ProjectSettings.globalize_path(target))

func _accepts(target: String, validate: Callable) -> bool:
	if not validate.is_valid():
		return is_readable(target)
	var data := {}
	return _apply_file(target, data) and bool(validate.call(data))

func _backup_temporary_path() -> String:
	return backup_path() + temporary_suffix

func _stage_backup(staging: String) -> bool:
	var absolute_staging := ProjectSettings.globalize_path(staging)
	if DirAccess.dir_exists_absolute(absolute_staging):
		return false
	if DirAccess.copy_absolute(ProjectSettings.globalize_path(path), absolute_staging) == OK and is_readable(staging):
		return true
	_remove_file(staging)
	return false

## 控えと書きかけも消す。本体だけ消すと、次に読んだときに控えから戻ってくる。
func erase() -> Error:
	if not enabled:
		return OK
	var absolute := ProjectSettings.globalize_path(path).simplify_path()
	if not _begin_write(absolute):
		return ERR_BUSY
	var error := OK
	if FileAccess.file_exists(path):
		error = DirAccess.remove_absolute(ProjectSettings.globalize_path(path))
	for extra: String in [backup_path(), temporary_path(), _backup_temporary_path(),
			_displaced_path(path), _displaced_path(backup_path())]:
		if FileAccess.file_exists(extra):
			var extra_error := DirAccess.remove_absolute(ProjectSettings.globalize_path(extra))
			if error == OK:
				error = extra_error
	_end_write(absolute)
	return error

func is_readable(target: String) -> bool:
	var file := FileAccess.open(target, FileAccess.READ)
	if file == null:
		return false
	var json := JSON.new()
	return json.parse(file.get_as_text()) == OK and json.data is Dictionary

## `JSON.parse_string` は使わない。失敗するとエンジンの ERROR が出て、壊れた保存が
## 見つかっただけで異常扱いになる。
func _apply_file(target: String, data: Dictionary) -> bool:
	var file := FileAccess.open(target, FileAccess.READ)
	if file == null:
		return false
	var json := JSON.new()
	if json.parse(file.get_as_text()) != OK or not json.data is Dictionary:
		return false
	for key: Variant in (json.data as Dictionary):
		data[key] = (json.data as Dictionary)[key]
	return true

## 既定値にしか無い項目だけ埋める。上書きはしない。読めた内容のほうが新しい。
static func _fill_missing(data: Dictionary, defaults: Dictionary) -> void:
	for key: Variant in defaults:
		if not data.has(key):
			data[key] = defaults[key]
