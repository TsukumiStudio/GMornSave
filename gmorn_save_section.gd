@tool
extends "../gmorn_debug_menu/gmorn_debug_menu_section.gd"

const PANEL := preload("gmorn_save_section.tscn")
const MODES := preload("gmorn_save_section_modes.tscn")

# テストでは外部アプリを起動せず、要求したパスを検証する。
var show_in_file_manager: Callable = OS.shell_show_in_file_manager
const STORE := preload("gmorn_save_store.gd")

## 削除する1ファイル。ディレクトリ単位では消さない。
@export var save_path := "user://save.json"
## 保存先が複数あるとき「タブ名 -> 保存先」を並べる。空でなければ `save_path` の代わりに使う。
@export var modes: Dictionary[String, String] = {}
## 旧版の自動取り込みを止める印が要るプロジェクトだけ指定する。
@export var migration_marker_path := ""

func create_control() -> Control:
	if modes.is_empty():
		return _create_panel(save_path)
	var root := MODES.instantiate()
	var tabs: TabBar = root.get_node("Tabs")
	for label: String in modes:
		tabs.add_tab(label)
	tabs.tab_changed.connect(func(index: int) -> void: _show_mode(root, index))
	_show_mode(root, tabs.current_tab)
	return root

## 欄ごと作り直す。使い回すと、削除の確認待ちが切り替えた先の保存へ効いてしまう。
func _show_mode(root: Control, index: int) -> void:
	var old := root.get_node_or_null("SaveSection")
	if old != null:
		root.remove_child(old)
		old.queue_free()
	root.add_child(_create_panel(modes.values()[index]))

func _create_panel(path: String) -> Control:
	var panel := PANEL.instantiate()
	panel.get_node("Snapshots").save_path = path
	panel.get_node("%FileName").tooltip_text = path
	var opener := panel.get_node("%Open")
	opener.action_text = "開く"
	opener.action = func() -> String:
		var target := path
		if not FileAccess.file_exists(path):
			target = path.get_base_dir()
			if not DirAccess.dir_exists_absolute(ProjectSettings.globalize_path(target)):
				return "セーブデータの置き場がまだありません"
		var error: Error = show_in_file_manager.call(ProjectSettings.globalize_path(target))
		return "セーブデータの場所を開きました" if error == OK else "開けませんでした: " + error_string(error)
	var control := panel.get_node("%Delete")
	control.action_text = "削除"
	control.requires_confirmation = true
	control.action = func() -> String:
		var error := erase_save(path)
		_refresh_updated(panel, path)
		return "セーブデータを削除しました" if error == OK else "削除できませんでした: " + error_string(error)
	# 実行中のゲームの保存に追いつくよう、毎秒見直す。
	panel.get_node("%RefreshTimer").timeout.connect(_refresh_updated.bind(panel, path))
	_refresh_updated(panel, path)
	return panel

func _refresh_updated(panel: Control, path: String = "") -> void:
	var update_path: String = path
	if update_path.is_empty():
		var snapshots: Node = panel.get_node("Snapshots")
		update_path = String(snapshots.get("save_path"))
	var label := panel.get_node("%FileName") as Label
	label.text = "今のセーブ（%s）" % updated_text(update_path)

func updated_text(path := save_path) -> String:
	if not FileAccess.file_exists(path):
		return "まだありません"
	var modified := FileAccess.get_modified_time(path)
	var bias := int(Time.get_time_zone_from_system().get("bias", 0)) * 60
	var date := Time.get_datetime_dict_from_unix_time(modified + bias)
	return "%04d/%02d/%02d %02d:%02d:%02d" % [date.year, date.month, date.day, date.hour, date.minute, date.second]

func erase_save(path := save_path) -> Error:
	if not path.begins_with("user://") or path.get_file().is_empty():
		return ERR_INVALID_PARAMETER
	# 印を先に書く。作れないなら既存セーブを消さない。
	if not migration_marker_path.is_empty():
		if not migration_marker_path.begins_with("user://"):
			return ERR_INVALID_PARAMETER
		var error := DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(migration_marker_path.get_base_dir()))
		if error != OK:
			return error
		var marker := FileAccess.open(migration_marker_path, FileAccess.WRITE)
		if marker == null:
			return FileAccess.get_open_error()
		marker.close()
	var store := STORE.new()
	store.path = path
	return store.erase()
