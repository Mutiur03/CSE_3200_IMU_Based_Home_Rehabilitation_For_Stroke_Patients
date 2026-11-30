extends Node3D

# Game State
enum DifficultyLevel {
	LEVEL_1_EASY = 1,     # Brunnstrom III-IV: Reaching-to-Grasp & Forward Extension
	LEVEL_2_MEDIUM = 2,   # Brunnstrom IV-V: Horizontal Abduction/Adduction & Weeding
	LEVEL_3_DIFFICULT = 3 # Brunnstrom V-VI: Coordination & Weather Shielding
}

enum ControlMode {
	HYBRID_AUTO,
	IMU_ONLY,
	MOUSE_ONLY,
	KEYBOARD_ONLY
}

enum ToolMode {
	SOIL_TROWEL,
	HAND_REACH,
	WATERING_CAN,
	PROTECTIVE_SHIELD
}

# Configuration
const DEFAULT_REPS: int = 3
const UDP_PORT: int = 4242
# Rep-completion events go to the IMU server, which pairs each rep with sensor features (server/README.md).
const SERVER_EVENT_URL: String = "http://127.0.0.1:8000/api/game_event"
# Desktop/lab: must equal the firmware's DEVICE_ID; override with `godot -- --device=imu_03`. Web build with a patient login: the server
# substitutes the patient's bound device, whatever is sent here.
var IMU_DEVICE_ID: String = _cmdline_device("imu_01")
# Difficulty = the level number (1 easiest .. 9 hardest): cursor gain falls from GAIN_EASIEST at level 1 to GAIN_HARDEST at level 9,
# so the arm must travel further per target. Which level comes next is decided by the server from movement quality
# (server/quality.py next_level). Placeholder values, not clinically derived.
const GAIN_EASIEST: float = 1.25
const GAIN_HARDEST: float = 0.8

# Load cell game: IMU still moves the cursor, squeezing the load cell is the action. 3 levels, no server adaptation.
# Force is in server game units (server LOAD_SCALE, kg once calibrated). Bands/holds are unvalidated placeholders, not clinical values.
const LOAD_LEVELS: Array = [
	{"name": "Gentle squeeze", "lo": 0.5, "hi": 2.0, "hold": 3.0, "g0": 0.0, "g1": 0.55, "tip": "Squeeze lightly. Too hard and the water stops."},
	{"name": "Steady squeeze", "lo": 2.0, "hi": 4.0, "hold": 4.0, "g0": 0.55, "g1": 0.95, "tip": "Firmer squeeze, held steady within the band."},
	{"name": "Long hold", "lo": 3.0, "hi": 5.0, "hold": 6.0, "g0": 0.95, "g1": 1.25, "tip": "Keep a strong, even squeeze for the whole hold."},
]
const LOAD_TIMEOUT_S: float = 1.5

# UI References
@onready var stage_label: Label = %StageLabel
@onready var task_name_label: Label = %TaskName
@onready var task_desc_label: Label = %TaskDesc
@onready var reps_label: Label = %RepsLabel
@onready var timer_label: Label = %TimerLabel
@onready var smoothness_label: Label = %SmoothnessLabel
@onready var posture_errors_label: Label = %PostureErrorsLabel
@onready var imu_status_label: Label = %IMUStatusLabel
@onready var imu_mode_button: Button = %IMUModeButton
@onready var calibrate_button: Button = %CalibrateButton

# Level Intro Dialog
@onready var scrim: ColorRect = $UI/Scrim
@onready var intro_dialog: Control = $UI/IntroDialog
@onready var intro_title: Label = %IntroTitle
@onready var intro_subtitle: Label = %IntroSubtitle
@onready var intro_objective: Label = %IntroObjective
@onready var intro_tasks_list: RichTextLabel = %IntroTasksList
@onready var intro_posture_tip: Label = %IntroPostureTip
@onready var start_level_button: Button = %StartLevelButton

# Overlays & Banners
@onready var warning_overlay: Control = $UI/WarningOverlay
@onready var warning_reason_label: Label = %ReasonLabel
@onready var encouragement_banner: Control = $UI/EncouragementBanner
@onready var encouragement_label: Label = %ToastLabel

# Clinical Summary Dialog
@onready var summary_dialog: Control = $UI/SummaryDialog
@onready var summary_title: Label = %SummaryTitle
@onready var summary_stats_label: RichTextLabel = %SummaryStatsLabel
@onready var summary_tasks_breakdown: RichTextLabel = %SummaryTasksBreakdown
@onready var summary_assessment_label: Label = %SummaryAssessmentLabel
@onready var continue_button: Button = %ContinueButton
@onready var replay_button: Button = %ReplayButton
@onready var export_button: Button = %ExportButton

# 3D World Nodes
@onready var potting_bench: Node3D = $PottingBench
@onready var plant_container: Node3D = $PottingBench/PlantContainer
@onready var seed_station: Node3D = $PottingBench/SeedStation
@onready var watering_can_station: Node3D = $PottingBench/WateringCanStation
@onready var hand_cursor: Node3D = $HandCursor3D
@onready var dynamic_3d_container: Node3D = $Dynamic3DContainer

# 3D Cursor Subnodes
@onready var trowel_node: Node3D = $HandCursor3D/Tools/Trowel
@onready var hand_node: Node3D = $HandCursor3D/Tools/Hand
@onready var watering_can_node: Node3D = $HandCursor3D/Tools/WateringCan
@onready var shield_node: Node3D = $HandCursor3D/Tools/Shield
@onready var held_seed_node: Node3D = $HandCursor3D/Tools/HeldSeed
@onready var cursor_halo: MeshInstance3D = $HandCursor3D/Halo
@onready var trajectory_mesh_instance: MeshInstance3D = $HandCursor3D/TrajectoryMesh

# 3D Plant Parts
@onready var pot_mesh: MeshInstance3D = $PottingBench/PlantContainer/PotBody
@onready var soil_mesh: MeshInstance3D = $PottingBench/PlantContainer/SoilSurface
@onready var stem_container: Node3D = $PottingBench/PlantContainer/StemContainer
@onready var stem_mesh: MeshInstance3D = $PottingBench/PlantContainer/StemContainer/Stem
@onready var foliage_container: Node3D = $PottingBench/PlantContainer/StemContainer/Foliage
@onready var flower_bloom: Node3D = $PottingBench/PlantContainer/StemContainer/FlowerBloom
@onready var soil_mounds_container: Node3D = $PottingBench/PlantContainer/SoilMounds
@onready var planted_seeds_container: Node3D = $PottingBench/PlantContainer/PlantedSeeds

# Materials for Dynamic Biofeedback
var pot_mat: StandardMaterial3D
var soil_mat: StandardMaterial3D
var stem_mat: StandardMaterial3D
var leaf_mat: StandardMaterial3D
var halo_mat: StandardMaterial3D

const COLOR_HEALTHY_GREEN: Color = Color(0.15, 0.85, 0.35)
const COLOR_HEALTHY_LEAF: Color = Color(0.22, 0.92, 0.42)
const COLOR_STRESSED_TAN: Color = Color(0.82, 0.58, 0.32)
const COLOR_STRESSED_LEAF: Color = Color(0.72, 0.48, 0.28)

# Network & IMU
var udp_server: PacketPeerUDP
var ws_url: String
var ws_peer: WebSocketPeer  # web build: tilt arrives over WebSocket /ws/game (browsers have no UDP)
var ws_retry_at: float = 0.0
var server_event_url: String = SERVER_EVENT_URL
var required_reps: int = DEFAULT_REPS  # web build: replaced by the patient plan's reps_per_level
var allowed_levels: Array[int] = []  # web build: plan's levels_allowed; empty = all 9
var control_mode: ControlMode = ControlMode.HYBRID_AUTO
var imu_connected: bool = false
var game_mode: String = "normal"  # "normal" (9 IMU levels) or "load" (3 load cell levels)
var start_menu: Control
var load_force: float = 0.0
var last_load_time: float = -100.0
var load_progress: float = 0.0
var peak_force: float = 0.0
var force_meter: Control  # live force bar, load cell game only
var meter_force: float = -1.0  # force shown on the meter, -1 = no load cell data
var _toast_tween: Tween
var last_packet_time: float = 0.0
var raw_pitch: float = 0.0
var raw_roll: float = 0.0
var raw_yaw: float = 0.0
var raw_trunk_lean: float = 0.0
var calib_pitch: float = 0.0
var calib_roll: float = 0.0
var filtered_pitch: float = 0.0
var filtered_roll: float = 0.0

# 3D Kinematics Workspace
var resting_center: Vector3 = Vector3(0.0, 0.60, 0.35)
var pot_center: Vector3 = Vector3(0.0, 0.45, 0.0)
var current_pos_3d: Vector3 = Vector3(0.0, 0.60, 0.35)
var target_pos_3d: Vector3 = Vector3(0.0, 0.60, 0.35)
var previous_pos_3d: Vector3 = Vector3(0.0, 0.60, 0.35)
var previous_vel_3d: Vector3 = Vector3.ZERO
var movement_speed: float = 0.0
var current_jerk: float = 0.0

# Compensatory Posture Tracking
var is_compensating: bool = false
var debounce_timer: float = 0.0
const TRUNK_LEAN_THRESHOLD: float = 18.0 # paper: therapists found warnings too sensitive; raise if needed
const SMOOTHNESS_HEALTHY_MIN: float = 25.0 # mean/peak speed %, below = "on and off" motion

# Game Flow State
var current_level: DifficultyLevel = DifficultyLevel.LEVEL_1_EASY
var current_task_index: int = 0
var current_stage: int = 1  # 1..9: each task is its own level (3 groups x 3 tasks)
var next_stage_hint: int = 0  # level the server wants next (set after a level's last rep); 0 = none, use plain progression
var level_scored_reps: int = 0  # how many reps the level score averages
var rule_q_up: int = 90  # thresholds as the server reports them with its decision
var rule_q_down: int = 60
var rule_adapt: bool = true
var last_level_quality = null  # server's mean quality for the level just played (Variant: null when nothing was scored)
var current_rep: int = 1
var is_task_active: bool = false
var task_completed: bool = false
var task_time: float = 0.0

# Task Progress
var dial_progress: float = 0.0
var holding_seed: bool = false
var holding_watering_can: bool = false
var is_pouring: bool = false
var water_poured_amount: float = 0.0
var active_targets: Array[Node3D] = []

# Plant Visual Animation
var plant_growth_scale: float = 0.0
var target_growth_scale: float = 0.0
var breeze_time: float = 0.0
var plant_healthy: bool = true
var drop_marker: MeshInstance3D

# Motion Trajectory Ribbon
var trajectory_points: Array[Vector3] = []
const MAX_TRAIL_POINTS: int = 50

# Halo Breathing Animation
var halo_pulse_time: float = 0.0

# Droplets
var active_droplets: Array[Dictionary] = []

# Clinical Telemetry per Repetition and Level
var session_records: Array[Dictionary] = []
var rep_posture_errors: int = 0
var rep_speed_samples: Array[float] = []
var rep_start_time_msec: int = 0
var rep_path_length: float = 0.0
var level_start_time_msec: int = 0
var level_run: int = 0  # bumped on every level (re)start and on the menu: stale rep timers and late server replies from an older run are ignored
var level_records_from: int = 0  # index in session_records where the current run of the level starts (the report shows only this run)

# Hands-free menus: tilting the wrist moves between buttons, a countdown presses the selected one, Enter/Space press it at once.
# UI comfort values, not clinical; tune them with patients.
const MENU_TILT_DEG: float = 25.0
const MENU_TILT_HOLD_S: float = 0.5
const AUTO_MENU_S: float = 20.0
const AUTO_INTRO_S: float = 10.0
const AUTO_SUMMARY_S: float = 20.0
var start_buttons: Array[Button] = []
var menu_key: String = ""  # which dialog the countdown belongs to; "" = re-arm next frame
var menu_focus: Button
var menu_timer: float = 0.0
var menu_tilt_time: float = 0.0
var menu_tilt_latched: bool = true  # wrist must come back to centre before the next tilt counts
var start_hint: Label
var intro_hint: Label
var summary_hint: Label


func _ready() -> void:
	_init_udp_server()
	_setup_materials()
	_connect_ui_signals()

	warning_overlay.hide()
	encouragement_banner.hide()
	summary_dialog.hide()

	intro_hint = _make_hint($UI/IntroDialog/VBox)
	summary_hint = _make_hint($UI/SummaryDialog/VBox)
	_build_start_menu()
	drop_marker = _make_drop_marker()


func _make_drop_marker() -> MeshInstance3D:
	# Glowing ring in the middle of the pot: shows where to bring the seed while it is in hand.
	var ring := TorusMesh.new()
	ring.inner_radius = 0.055
	ring.outer_radius = 0.075
	var mat := StandardMaterial3D.new()
	mat.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	mat.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	mat.albedo_color = Color(1.0, 0.85, 0.2, 0.9)
	ring.material = mat
	var m := MeshInstance3D.new()
	m.mesh = ring
	m.position = Vector3(0, 0.01, 0)
	m.visible = false
	$PottingBench/PlantContainer.add_child(m)
	return m


func _make_hint(parent: Control) -> Label:
	var l := Label.new()
	l.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	l.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	l.add_theme_color_override("font_color", Color("A7B5A2"))
	parent.add_child(l)
	return l


func _build_start_menu() -> void:
	start_menu = PanelContainer.new()
	start_menu.theme_type_variation = &"DialogPanel"
	start_menu.custom_minimum_size = Vector2(520, 0)
	start_menu.set_anchors_preset(Control.PRESET_CENTER)
	start_menu.grow_horizontal = Control.GROW_DIRECTION_BOTH
	start_menu.grow_vertical = Control.GROW_DIRECTION_BOTH
	var box := VBoxContainer.new()
	box.add_theme_constant_override("separation", 14)
	start_menu.add_child(box)
	var title := Label.new()
	title.theme_type_variation = &"TitleLabel"
	title.text = "Choose your game"
	box.add_child(title)
	var options: Array = [
		["Normal game", "9 levels. Move the cursor with your arm (IMU).", "normal"],
		["Load cell game", "3 levels. Only squeeze the load cell, no arm movement.", "load"],
	]
	for o in options:
		var b := Button.new()
		b.text = o[0]
		if o[2] == "normal":
			b.theme_type_variation = &"PrimaryButton"
		b.pressed.connect(_on_mode_chosen.bind(o[2]))
		box.add_child(b)
		start_buttons.append(b)
		var d := Label.new()
		d.text = o[1]
		d.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
		box.add_child(d)
	start_hint = _make_hint(box)
	$UI.add_child(start_menu)
	scrim.visible = true

	force_meter = Control.new()
	force_meter.custom_minimum_size = Vector2(380, 74)
	force_meter.size = Vector2(380, 74)
	force_meter.position = Vector2(32, 200)
	force_meter.mouse_filter = Control.MOUSE_FILTER_IGNORE
	force_meter.visible = false
	force_meter.draw.connect(_draw_force_meter)
	$UI.add_child(force_meter)


func _draw_force_meter() -> void:
	var lv: Dictionary = LOAD_LEVELS[current_stage - 1]
	var w: float = force_meter.size.x
	var max_f: float = float(lv["hi"]) * 1.5
	var font: Font = ThemeDB.fallback_font
	force_meter.draw_rect(Rect2(0, 0, w, 74), Color(0.04, 0.07, 0.055, 0.8))
	var label: String = "Force: no data (hold Space to test)" if meter_force < 0.0 else "Force: %.2f kg" % meter_force
	force_meter.draw_string(font, Vector2(10, 20), label, HORIZONTAL_ALIGNMENT_LEFT, -1, 16, Color.WHITE)
	var bx := 10.0
	var bw: float = w - 20.0
	force_meter.draw_rect(Rect2(bx, 30, bw, 18), Color(1, 1, 1, 0.12))
	var x0: float = bx + bw * float(lv["lo"]) / max_f
	var x1: float = bx + bw * float(lv["hi"]) / max_f
	force_meter.draw_rect(Rect2(x0, 30, x1 - x0, 18), Color(0.3, 0.85, 0.4, 0.45))  # target band
	if meter_force >= 0.0:
		var mx: float = bx + bw * clampf(meter_force / max_f, 0.0, 1.0)
		var in_band: bool = meter_force >= float(lv["lo"]) and meter_force <= float(lv["hi"])
		force_meter.draw_rect(Rect2(mx - 2, 26, 4, 26), Color(0.6, 1.0, 0.6) if in_band else Color(1.0, 0.7, 0.3))
	force_meter.draw_rect(Rect2(bx, 58, bw, 8), Color(1, 1, 1, 0.12))
	force_meter.draw_rect(Rect2(bx, 58, bw * clampf(load_progress, 0.0, 1.0), 8), Color(0.96, 0.72, 0.25))


func _post_to_server(path: String) -> void:
	# Fire and forget: the game must keep working when the server is not running.
	var http := HTTPRequest.new()
	add_child(http)
	http.request_completed.connect(func(_r, _c, _h, _b): http.queue_free())
	if http.request(server_event_url.replace("game_event", path), [], HTTPClient.METHOD_POST) != OK:
		http.queue_free()


func _fetch_plan(origin: String) -> void:
	# Web build only: the portal's per-patient plan (reps per level, allowed levels). Any failure keeps the defaults.
	var http := HTTPRequest.new()
	add_child(http)
	http.request_completed.connect(_on_plan_loaded.bind(http))
	if http.request(origin + "/api/plan") != OK:
		http.queue_free()


func _on_plan_loaded(_result: int, code: int, _headers: PackedStringArray, body: PackedByteArray, http: HTTPRequest) -> void:
	http.queue_free()
	if code != 200:
		return  # 404 no plan, 401 not logged in, 0 network error: defaults
	var plan = JSON.parse_string(body.get_string_from_utf8())
	if not plan is Dictionary:
		return
	var levels: Array[int] = []
	for l in plan.get("levels_allowed", []):
		if int(l) >= 1 and int(l) <= 9 and not levels.has(int(l)):
			levels.append(int(l))
	levels.sort()
	allowed_levels = levels
	required_reps = clampi(int(plan.get("reps_per_level", DEFAULT_REPS)), 1, 50)
	var shown: String = "levels " + str(allowed_levels) if not allowed_levels.is_empty() else "all levels"
	print("[plan] loaded: %s, %d reps per level" % [shown, required_reps])
	_show_encouragement("Plan loaded: %s, %d reps per level." % [shown, required_reps])


func _nearest_allowed_level(stage: int) -> int:
	var best: int = stage
	for l in allowed_levels:
		if not allowed_levels.has(best) or absi(l - stage) < absi(best - stage):
			best = l
	return best


func _tare_load_cell() -> void:
	_post_to_server("tare_load/" + IMU_DEVICE_ID)  # server makes the current reading 0 kg; cell must be unloaded
	_show_encouragement("Load cell zeroed. Keep it unloaded.")


func _show_start_menu() -> void:
	level_run += 1
	is_task_active = false
	intro_dialog.hide()
	summary_dialog.hide()
	start_menu.show()


func _on_mode_chosen(mode: String) -> void:
	game_mode = mode
	start_menu.hide()
	session_records.clear()
	soil_mat.albedo_color = Color(0.32, 0.22, 0.14)
	show_level_intro(1)


static func _cmdline_device(fallback: String) -> String:
	for a in OS.get_cmdline_user_args():
		if a.begins_with("--device="):
			return a.trim_prefix("--device=")
	return fallback


func _init_udp_server() -> void:
	if OS.has_feature("web"):
		# Game is served by the IMU server at /play/, so talk back to the same origin.
		var origin: String = str(JavaScriptBridge.eval("window.location.origin"))
		server_event_url = origin + "/api/game_event"
		ws_peer = WebSocketPeer.new()
		ws_url = origin.replace("http", "ws") + "/ws/game"  # http->ws, https->wss
		ws_peer.connect_to_url(ws_url)
		_fetch_plan(origin)
		return
	udp_server = PacketPeerUDP.new()
	var err = udp_server.bind(UDP_PORT, "0.0.0.0")
	if err == OK:
		print("[UERG 3D] UDP Server listening on port %d" % UDP_PORT)
	else:
		push_warning("[UERG 3D] UDP port %d notice (Code: %d) - Hybrid fallback ready." % [UDP_PORT, err])


func _setup_materials() -> void:
	pot_mat = pot_mesh.material_override as StandardMaterial3D
	if not pot_mat:
		pot_mat = StandardMaterial3D.new()
		pot_mat.albedo_color = Color(0.82, 0.42, 0.24)
		pot_mesh.material_override = pot_mat

	soil_mat = soil_mesh.material_override as StandardMaterial3D
	if not soil_mat:
		soil_mat = StandardMaterial3D.new()
		soil_mat.albedo_color = Color(0.32, 0.22, 0.14)
		soil_mesh.material_override = soil_mat

	stem_mat = stem_mesh.material_override as StandardMaterial3D
	if not stem_mat:
		stem_mat = StandardMaterial3D.new()
		stem_mat.albedo_color = COLOR_HEALTHY_GREEN
		stem_mesh.material_override = stem_mat

	leaf_mat = StandardMaterial3D.new()
	leaf_mat.albedo_color = COLOR_HEALTHY_LEAF
	for leaf in foliage_container.get_children():
		if leaf is MeshInstance3D:
			leaf.material_override = leaf_mat

	halo_mat = cursor_halo.material_override as StandardMaterial3D
	if not halo_mat:
		halo_mat = StandardMaterial3D.new()
		halo_mat.albedo_color = Color(0.2, 0.65, 1.0, 0.85)
		halo_mat.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
		halo_mat.emission_enabled = true
		halo_mat.emission = Color(0.2, 0.65, 1.0)
		cursor_halo.material_override = halo_mat


func _connect_ui_signals() -> void:
	calibrate_button.pressed.connect(calibrate_imu)
	imu_mode_button.pressed.connect(_on_toggle_input_mode)
	start_level_button.pressed.connect(_on_start_level_button_pressed)
	continue_button.pressed.connect(_on_summary_continue_pressed)
	replay_button.pressed.connect(_on_summary_replay_pressed)
	export_button.pressed.connect(_on_export_data_pressed)


func calibrate_imu() -> void:
	calib_pitch = raw_pitch
	calib_roll = raw_roll
	filtered_pitch = 0.0
	filtered_roll = 0.0
	target_pos_3d = resting_center
	current_pos_3d = resting_center
	_show_encouragement("IMU centred. This position is now neutral.", false)


func _on_toggle_input_mode() -> void:
	control_mode = ((int(control_mode) + 1) % 4) as ControlMode
	_update_imu_status_ui()


var _web_fullscreen_done := false


func _input(event: InputEvent) -> void:
	# Standalone web build only: go fullscreen on the first click/key (browsers need a user gesture). Embedded in the site, the page goes fullscreen itself.
	if OS.has_feature("web") and not _web_fullscreen_done and JavaScriptBridge.eval("window.self === window.top") and ((event is InputEventMouseButton and event.pressed) or (event is InputEventKey and event.pressed)):
		_web_fullscreen_done = true
		DisplayServer.window_set_mode(DisplayServer.WINDOW_MODE_FULLSCREEN)
	if event is InputEventKey and event.is_pressed():
		if event.keycode == KEY_C:
			calibrate_imu()
		elif event.keycode == KEY_M:
			_on_toggle_input_mode()
		elif event.keycode == KEY_Z and game_mode == "load":
			_tare_load_cell()
		elif event.keycode == KEY_ESCAPE:
			_show_start_menu()
		elif event.keycode == KEY_R and summary_dialog.visible:
			_on_summary_replay_pressed()
		elif event.keycode == KEY_N and summary_dialog.visible:
			_on_summary_continue_pressed()
		elif event.keycode >= KEY_1 and event.keycode <= KEY_9 and not start_menu.visible:
			show_level_intro(event.keycode - KEY_1 + 1)


func show_level_intro(stage: int) -> void:
	# 9 levels, one task each: stage 1-3 = old level 1 tasks, 4-6 = old level 2, 7-9 = old level 3.
	current_stage = clampi(stage, 1, 3 if game_mode == "load" else 9)
	if game_mode != "load":
		current_stage = _nearest_allowed_level(current_stage)  # plan restriction (web build); no-op when allowed_levels is empty
	current_level = (int((current_stage - 1) / 3.0) + 1) as DifficultyLevel
	current_task_index = (current_stage - 1) % 3
	current_rep = 1
	is_task_active = false
	task_completed = false
	next_stage_hint = 0
	last_level_quality = null
	level_scored_reps = 0
	level_run += 1
	level_records_from = session_records.size()

	summary_dialog.hide()
	warning_overlay.hide()
	_reset_level_scene()

	var tasks: Array = []
	match current_level:
		DifficultyLevel.LEVEL_1_EASY:
			intro_title.text = "Reach and grasp"
			intro_subtitle.text = "Level %d of 9, easy. For Brunnstrom stages III–IV" % current_stage
			intro_objective.text = "Builds forward reach (shoulder flexion, elbow extension) and reach-to-grasp control while your trunk stays still."
			tasks = [
				["Dial the soil", "Reach forward into the pot and stir in slow circles."],
				["Sow the seeds", "Reach left, pick up a seed, and carry it to the pot."],
				["Water the pot", "Reach right, lift the watering can, and pour over the plant."],
			]
			intro_posture_tip.text = "Keep your back against the chair. Reach with your arm, not your chest."
			stage_label.text = "Level %d of 9, Brunnstrom stages III–IV" % current_stage
			target_growth_scale = 0.0
			flower_bloom.visible = false

		DifficultyLevel.LEVEL_2_MEDIUM:
			intro_title.text = "Sweep across the bed"
			intro_subtitle.text = "Level %d of 9, medium. For Brunnstrom stages IV–V" % current_stage
			intro_objective.text = "Widens side-to-side reach (horizontal abduction and adduction) to move outside basic synergy patterns."
			tasks = [
				["Weeding", "Reach left, centre, and right to pull out each weed."],
				["Clear the bugs", "Brush the pests off the leaves."],
				["Photosynthesis", "Guide the sunlight onto the plant."],
			]
			intro_posture_tip.text = "Move your shoulder smoothly. Keep it low; don't shrug or hike it."
			stage_label.text = "Level %d of 9, Brunnstrom stages IV–V" % current_stage
			target_growth_scale = 0.95
			flower_bloom.visible = false

		DifficultyLevel.LEVEL_3_DIFFICULT:
			intro_title.text = "Shelter the tree"
			intro_subtitle.text = "Level %d of 9, difficult. For Brunnstrom stages V–VI" % current_stage
			intro_objective.text = "Trains fine control, quick protective reaching, and coordination as the weather changes."
			tasks = [
				["Block the wind", "Hold the shield in front of the young tree."],
				["Block the lightning", "Move the shield under each bolt before it lands."],
				["Catch the sunlight", "Guide full sunlight onto the tree until it blooms."],
			]
			intro_posture_tip.text = "Keep each movement fluid and your trunk steady."
			stage_label.text = "Level %d of 9, Brunnstrom stages V–VI" % current_stage
			target_growth_scale = 1.25
			flower_bloom.visible = true

	# One task per level: show it as the level's title and only task.
	intro_title.text = tasks[current_task_index][0]
	intro_tasks_list.text = _format_task_list([tasks[current_task_index]], current_stage)
	start_level_button.text = "Start level %d" % current_stage
	if game_mode == "load":
		_fill_load_intro()
	intro_dialog.modulate.a = 0.0
	intro_dialog.show()
	start_level_button.grab_focus()
	create_tween().tween_property(intro_dialog, "modulate:a", 1.0, 0.3).set_ease(Tween.EASE_OUT)


func _reset_level_scene() -> void:
	# Every (re)start of a level begins on a clean bench: nothing left over from the previous run.
	_clear_dynamic_objects()
	var dug := game_mode != "load" and current_level == DifficultyLevel.LEVEL_1_EASY and current_task_index > 0  # levels 2-3 sit on level 1's dug soil (backdrop, not progress)
	for n in soil_mounds_container.get_children():
		n.visible = dug
	for n in planted_seeds_container.get_children():
		n.visible = false
	soil_mat.albedo_color = Color(0.32, 0.22, 0.14)
	dial_progress = 0.0
	water_poured_amount = 0.0
	holding_seed = false
	holding_watering_can = false
	is_pouring = false
	load_progress = 0.0
	peak_force = 0.0
	plant_healthy = true
	watering_can_node.rotation_degrees = Vector3.ZERO
	held_seed_node.visible = false
	trajectory_points.clear()
	_update_trajectory_mesh()
	task_time = 0.0
	timer_label.text = "0.0 s"
	posture_errors_label.text = "0"


func _update_menu_nav(delta: float) -> void:
	# Patient can drive every dialog without a mouse: tilt wrist left/right (or arrow keys) to pick, wait or press Enter.
	var choices: Array[Button] = []
	var default_btn: Button
	var key := ""
	var wait := 0.0
	var hint: Label
	if start_menu.visible:
		choices = start_buttons
		default_btn = start_buttons[0]
		key = "menu"
		wait = AUTO_MENU_S
		hint = start_hint
	elif summary_dialog.visible:
		choices = [replay_button, continue_button]
		default_btn = continue_button
		key = "summary:%d" % level_run
		wait = AUTO_SUMMARY_S
		hint = summary_hint
	elif intro_dialog.visible:
		choices = [start_level_button]
		default_btn = start_level_button
		key = "intro:%d" % level_run
		wait = AUTO_INTRO_S
		hint = intro_hint
	if key != menu_key:
		menu_key = key
		menu_focus = null
		menu_tilt_time = 0.0
		menu_tilt_latched = true  # a tilt still held from play must not pick straight away
		if default_btn:
			default_btn.grab_focus()
	if choices.is_empty():
		return

	var focused: Button = null
	for b in choices:
		if b.has_focus():
			focused = b
	if focused == null:
		focused = default_btn
		focused.grab_focus()

	if imu_connected:
		var rel := wrapf(raw_roll - calib_roll, -180.0, 180.0)
		if absf(rel) < MENU_TILT_DEG * 0.5:
			menu_tilt_latched = false
			menu_tilt_time = 0.0
		elif absf(rel) > MENU_TILT_DEG and not menu_tilt_latched:
			menu_tilt_time += delta
			if menu_tilt_time >= MENU_TILT_HOLD_S:
				menu_tilt_latched = true
				focused = choices[clampi(choices.find(focused) + (1 if rel > 0.0 else -1), 0, choices.size() - 1)]
				focused.grab_focus()

	if focused != menu_focus:  # new selection: give the patient the full time again
		menu_focus = focused
		menu_timer = wait
	menu_timer -= delta
	var secs := int(ceilf(menu_timer))
	if choices.size() == 1:
		hint.text = "Starting by itself in %d s. Press Enter to start now. Press C to re-centre the wristband." % secs
	else:
		hint.text = "\"%s\" in %d s. Tilt your wrist left or right (or use the arrow keys) to choose, Enter to confirm." % [focused.text, secs]
	if menu_timer <= 0.0:
		menu_key = ""
		focused.pressed.emit()


func _fill_load_intro() -> void:
	var lv: Dictionary = LOAD_LEVELS[current_stage - 1]
	intro_title.text = "Water the plant: " + lv["name"]
	intro_subtitle.text = "Load cell level %d of 3" % current_stage
	intro_objective.text = "Builds grip and pressing force control. Squeeze the load cell so the force stays inside the target band until the plant is watered. No arm movement needed."
	intro_tasks_list.text = _format_task_list([["Squeeze and hold", "Force %.1f to %.1f for %.0f s, %d times." % [lv["lo"], lv["hi"], lv["hold"], required_reps]]])
	intro_posture_tip.text = lv["tip"] + " Keep the load cell unloaded when you press Start (it zeroes then; Z zeroes again). No load cell? Hold Space to test."
	stage_label.text = "Load cell level %d of 3" % current_stage
	target_growth_scale = lv["g0"]
	flower_bloom.visible = false


func _format_task_list(tasks: Array, first_number: int = 1) -> String:
	var lines: PackedStringArray = []
	for i in tasks.size():
		lines.append("[color=#F4B740][b]%d[/b][/color]   [b]%s[/b]   [color=#A7B5A2]%s[/color]" % [i + first_number, tasks[i][0], tasks[i][1]])
	return "\n".join(lines)


func _on_start_level_button_pressed() -> void:
	intro_dialog.hide()
	if game_mode == "load":
		_tare_load_cell()
	level_start_time_msec = Time.get_ticks_msec()
	_show_encouragement("Level %d of 9." % current_stage)
	start_task()


func start_task() -> void:
	is_task_active = true
	task_completed = false
	task_time = 0.0
	holding_seed = false
	holding_watering_can = false
	is_pouring = false
	trajectory_points.clear()
	_update_trajectory_mesh()
	plant_healthy = true  # tan/green is feedback for one rep, not carried into the next
	watering_can_node.rotation_degrees = Vector3.ZERO
	if current_level == DifficultyLevel.LEVEL_1_EASY and current_task_index == 0:
		for n in soil_mounds_container.get_children():  # dial progress restarts every dial rep, so its mounds do too
			n.visible = false

	_clear_dynamic_objects()

	if game_mode == "load":
		_start_load_task()
		return

	var task_name = ""
	var task_desc = ""

	match current_level:
		DifficultyLevel.LEVEL_1_EASY:
			match current_task_index:
				0:
					task_name = "Task 1: Dial the Soil"
					task_desc = "Extend your arm forward into the pot and make circular strokes to cultivate soil."
					_set_active_tool(ToolMode.SOIL_TROWEL)
					dial_progress = 0.0
				1:
					task_name = "Task 2: Pick Up Seeds to Sow"
					task_desc = "Reach left to grasp a golden seed, carry it over the pot, and plant it."
					_set_active_tool(ToolMode.HAND_REACH)
					seed_station.visible = true
				2:
					task_name = "Task 3: Water the Potting"
					task_desc = "Reach right to pick up the watering can, bring it over the pot, and pour water."
					_set_active_tool(ToolMode.HAND_REACH)
					watering_can_station.visible = true
					water_poured_amount = 0.0

		DifficultyLevel.LEVEL_2_MEDIUM:
			match current_task_index:
				0:
					task_name = "Task 1: Weeding"
					task_desc = "Perform horizontal arm reach (abduction/adduction) to pull out weeds across the bed."
					_set_active_tool(ToolMode.HAND_REACH)
					_spawn_3d_weeds()
				1:
					task_name = "Task 2: Deinsectization"
					task_desc = "Reach forward across plant leaves to gently brush away harmful garden bugs."
					_set_active_tool(ToolMode.HAND_REACH)
					_spawn_3d_bugs()
				2:
					task_name = "Task 3: Photosynthesis"
					task_desc = "Guide the reflective sunlight beams to energize foliage."
					_set_active_tool(ToolMode.PROTECTIVE_SHIELD)
					_spawn_3d_sunlight()

		DifficultyLevel.LEVEL_3_DIFFICULT:
			match current_task_index:
				0:
					task_name = "Task 1: Block Wind for Tree"
					task_desc = "Coordinated spatial reach: position shield against incoming wind gusts."
					_set_active_tool(ToolMode.PROTECTIVE_SHIELD)
					_spawn_3d_wind()
				1:
					task_name = "Task 2: Block Lightning"
					task_desc = "Rapid reaction reaching: position protective shield under lightning bolts."
					_set_active_tool(ToolMode.PROTECTIVE_SHIELD)
					_spawn_3d_lightning()
				2:
					task_name = "Task 3: Receive Sunlight"
					task_desc = "Orient canopy to receive full sunlight for final blossom!"
					_set_active_tool(ToolMode.PROTECTIVE_SHIELD)
					_spawn_3d_sunlight()

	task_name_label.text = task_name
	task_desc_label.text = task_desc
	reps_label.text = "%d of %d" % [current_rep, required_reps]

	rep_start_time_msec = Time.get_ticks_msec()
	rep_posture_errors = 0
	rep_speed_samples.clear()
	rep_path_length = 0.0


func _start_load_task() -> void:
	var lv: Dictionary = LOAD_LEVELS[current_stage - 1]
	load_progress = 0.0
	peak_force = 0.0
	soil_mat.albedo_color = Color(0.32, 0.22, 0.14)
	_set_active_tool(ToolMode.WATERING_CAN)
	task_name_label.text = "Water the plant: " + lv["name"]
	task_desc_label.text = "Squeeze the load cell: force %.1f to %.1f for %.0f s." % [lv["lo"], lv["hi"], lv["hold"]]
	reps_label.text = "%d of %d" % [current_rep, required_reps]
	rep_start_time_msec = Time.get_ticks_msec()
	rep_posture_errors = 0
	rep_speed_samples.clear()
	rep_path_length = 0.0


func _process_load_level(delta: float) -> void:
	var lv: Dictionary = LOAD_LEVELS[current_stage - 1]
	var force: float = -1.0  # -1 = no load cell data
	if Input.is_key_pressed(KEY_SPACE):
		force = (lv["lo"] + lv["hi"]) / 2.0  # keyboard test stand-in
	elif Time.get_ticks_msec() / 1000.0 - last_load_time < LOAD_TIMEOUT_S:
		force = maxf(load_force, 0.0)
	peak_force = maxf(peak_force, force)
	meter_force = force
	force_meter.queue_redraw()

	var good := false
	var msg: String
	if force < 0.0:
		msg = "Waiting for the load cell. Hold Space to test without it."
	elif force < lv["lo"]:
		msg = "Squeeze a little harder (%.1f, need %.1f to %.1f)." % [force, lv["lo"], lv["hi"]]
	elif force > lv["hi"]:
		msg = "Ease off a little (%.1f, need %.1f to %.1f)." % [force, lv["lo"], lv["hi"]]
	else:
		good = true
		msg = "Good, hold it there (%.1f)." % force
	task_desc_label.text = msg

	watering_can_node.rotation_degrees = Vector3(-35, 0, 0) if good else Vector3.ZERO
	if good:
		load_progress += delta / lv["hold"]
		soil_mat.albedo_color = Color(0.32, 0.22, 0.14).lerp(Color(0.18, 0.11, 0.06), clampf(load_progress, 0.0, 1.0))
		if randf() < 0.40:
			_spawn_water_droplet()
	var overall: float = (float(current_rep - 1) + clampf(load_progress, 0.0, 1.0)) / float(required_reps)
	target_growth_scale = lerpf(lv["g0"], lv["g1"], overall)
	flower_bloom.visible = current_stage == 3 and overall > 0.95
	if load_progress >= 1.0:
		watering_can_node.rotation_degrees = Vector3.ZERO
		_complete_current_repetition()


func _set_active_tool(tool: ToolMode) -> void:
	trowel_node.visible = (tool == ToolMode.SOIL_TROWEL)
	hand_node.visible = (tool == ToolMode.HAND_REACH)
	watering_can_node.visible = (tool == ToolMode.WATERING_CAN)
	shield_node.visible = (tool == ToolMode.PROTECTIVE_SHIELD)
	if held_seed_node:
		held_seed_node.visible = false


func _process(delta: float) -> void:
	breeze_time += delta
	halo_pulse_time += delta
	_process_udp_packets()
	_update_imu_status_ui()
	_update_cursor_movement(delta)
	_update_plant_animation(delta)
	_update_droplets(delta)
	_update_halo_pulse(delta)
	scrim.visible = intro_dialog.visible or summary_dialog.visible or start_menu.visible
	_update_menu_nav(delta)

	force_meter.visible = game_mode == "load" and is_task_active and not task_completed
	if not is_task_active or task_completed:
		return

	if is_compensating:
		_set_halo_warning(true)
		return
	else:
		_set_halo_warning(false)

	task_time += delta
	timer_label.text = "%.1f s" % task_time

	rep_speed_samples.append(movement_speed * 100.0)
	var smoothness = 100.0 - clampf(current_jerk * 3.0, 0.0, 60.0)
	smoothness_label.text = "%d%%" % int(smoothness)
	posture_errors_label.text = str(rep_posture_errors)

	if game_mode == "load":
		_process_load_level(delta)
		return

	match current_level:
		DifficultyLevel.LEVEL_1_EASY:
			_process_easy_level_3d(delta)
		DifficultyLevel.LEVEL_2_MEDIUM, DifficultyLevel.LEVEL_3_DIFFICULT:
			_process_multitarget_level_3d(delta)


func _process_udp_packets() -> void:
	var peer: Object = udp_server if udp_server else ws_peer
	if not peer:
		return

	if ws_peer:
		ws_peer.poll()
		var now_s := Time.get_ticks_msec() / 1000.0
		# Reconnect after a server restart, at most every 2 s; 1008 = policy close (not a patient / no device bound): retrying won't help.
		if ws_peer.get_ready_state() == WebSocketPeer.STATE_CLOSED and ws_peer.get_close_code() != 1008 and now_s >= ws_retry_at:
			ws_retry_at = now_s + 2.0
			ws_peer.connect_to_url(ws_url)
	while peer.get_available_packet_count() > 0:
		var packet = peer.get_packet()
		var text = packet.get_string_from_utf8().strip_edges()
		if text.is_empty():
			continue

		last_packet_time = Time.get_ticks_msec() / 1000.0
		_parse_packet(text)

	var time_now = Time.get_ticks_msec() / 1000.0
	imu_connected = (time_now - last_packet_time) < 1.5


func _parse_packet(text: String) -> void:
	if text.begins_with("{") and text.ends_with("}"):
		var json = JSON.new()
		if json.parse(text) == OK and json.data is Dictionary:
			var d: Dictionary = json.data
			raw_pitch = float(d.get("pitch", raw_pitch))
			raw_roll = float(d.get("roll", raw_roll))
			raw_yaw = float(d.get("yaw", raw_yaw))
			raw_trunk_lean = float(d.get("trunk_lean", 0.0))
			if d.has("load"):
				load_force = float(d["load"])
				last_load_time = Time.get_ticks_msec() / 1000.0
		return  # malformed JSON: drop it; the CSV branch below would read it as 0,0

	var parts = text.split(",")
	if parts.size() >= 2:
		raw_pitch = float(parts[0])
		raw_roll = float(parts[1])
		if parts.size() >= 3:
			raw_yaw = float(parts[2])
		if parts.size() >= 4:
			raw_trunk_lean = float(parts[3])


func _update_cursor_movement(delta: float) -> void:
	if game_mode == "load":  # load cell game: no arm movement, the watering can stays over the pot
		current_pos_3d = pot_center + Vector3(0.08, 0.15, 0.0)
		target_pos_3d = current_pos_3d
		previous_pos_3d = current_pos_3d
		hand_cursor.position = current_pos_3d
		movement_speed = 0.0
		current_jerk = 0.0
		return

	var active_input = control_mode
	if control_mode == ControlMode.HYBRID_AUTO:
		active_input = ControlMode.IMU_ONLY if imu_connected else ControlMode.MOUSE_ONLY

	match active_input:
		ControlMode.IMU_ONLY:
			var rel_p = raw_pitch - calib_pitch
			var rel_r = wrapf(raw_roll - calib_roll, -180.0, 180.0)  # roll is +-180: palm-down -> palm-up crosses the seam
			filtered_pitch = lerpf(filtered_pitch, rel_p, 0.3)
			filtered_roll = lerpf(filtered_roll, rel_r, 0.3)

			var gain: float = lerpf(GAIN_EASIEST, GAIN_HARDEST, (current_stage - 1) / 8.0)
			var x = filtered_roll * 0.016 * gain
			var z = -filtered_pitch * 0.018 * gain
			var y = absf(filtered_pitch) * 0.003 * gain
			target_pos_3d = resting_center + Vector3(x, y, z)

		ControlMode.MOUSE_ONLY:
			var vp = get_viewport()
			if vp:
				var m = vp.get_mouse_position()
				var s = vp.get_visible_rect().size
				var nx = (m.x / s.x) * 2.0 - 1.0
				var ny = (m.y / s.y) * 2.0 - 1.0
				target_pos_3d = Vector3(nx * 0.55, 0.58 - ny * 0.05, ny * 0.35 + 0.10)

		ControlMode.KEYBOARD_ONLY:
			var dir = Vector3.ZERO
			if Input.is_action_pressed("ui_right") or Input.is_key_pressed(KEY_D):
				dir.x += 1.0
			if Input.is_action_pressed("ui_left") or Input.is_key_pressed(KEY_A):
				dir.x -= 1.0
			if Input.is_action_pressed("ui_up") or Input.is_key_pressed(KEY_W):
				dir.z -= 1.0
			if Input.is_action_pressed("ui_down") or Input.is_key_pressed(KEY_S):
				dir.z += 1.0
			if Input.is_key_pressed(KEY_E):
				dir.y += 1.0
			if Input.is_key_pressed(KEY_Q):
				dir.y -= 1.0
			if dir.length_squared() > 0:
				target_pos_3d += dir.normalized() * 0.8 * delta

	target_pos_3d.x = clampf(target_pos_3d.x, -0.65, 0.65)
	target_pos_3d.y = clampf(target_pos_3d.y, 0.48, 0.95)
	target_pos_3d.z = clampf(target_pos_3d.z, -0.35, 0.55)

	current_pos_3d = current_pos_3d.lerp(target_pos_3d, clampf(14.0 * delta, 0.05, 1.0))
	hand_cursor.position = current_pos_3d

	# Tilt the cursor in movement direction for a living feel
	var move_dir = target_pos_3d - current_pos_3d
	var tilt_x = clampf(move_dir.z * 4.0, -0.35, 0.35)
	var tilt_z = clampf(-move_dir.x * 4.0, -0.35, 0.35)
	hand_cursor.rotation = hand_cursor.rotation.lerp(Vector3(tilt_x, 0, tilt_z), clampf(8.0 * delta, 0.05, 1.0))

	var disp = current_pos_3d - previous_pos_3d
	rep_path_length += disp.length()
	var vel = disp / delta
	movement_speed = vel.length()
	var accel = (vel - previous_vel_3d) / delta
	current_jerk = accel.length()

	previous_pos_3d = current_pos_3d
	previous_vel_3d = vel

	if not is_task_active or task_completed:  # trail = this rep's path only; menus and pauses draw nothing
		if not trajectory_points.is_empty():
			trajectory_points.clear()
			_update_trajectory_mesh()
	elif trajectory_points.is_empty() or current_pos_3d.distance_squared_to(trajectory_points.back()) > 0.0009:
		trajectory_points.append(current_pos_3d)
		if trajectory_points.size() > MAX_TRAIL_POINTS:
			trajectory_points.pop_front()
		_update_trajectory_mesh()

	var torso_lean = absf(raw_trunk_lean) > TRUNK_LEAN_THRESHOLD or Input.is_key_pressed(KEY_T)
	if torso_lean:
		debounce_timer += delta
		if debounce_timer >= 0.25 and not is_compensating:
			is_compensating = true
			rep_posture_errors += 1
			plant_healthy = false
			warning_reason_label.text = "Your trunk is leaning forward. Rest your back against the chair and the exercise resumes on its own."
			warning_overlay.show()
	else:
		if debounce_timer > 0.0:
			debounce_timer -= delta * 2.0
		if is_compensating and debounce_timer <= 0.0:
			is_compensating = false
			warning_overlay.hide()
			_show_encouragement("Good posture. Carry on.", false)


func _update_trajectory_mesh() -> void:
	if not (trajectory_mesh_instance.mesh is ImmediateMesh):
		return
	var imm: ImmediateMesh = trajectory_mesh_instance.mesh as ImmediateMesh
	imm.clear_surfaces()
	if trajectory_points.size() < 2:
		return
	imm.surface_begin(Mesh.PRIMITIVE_LINE_STRIP)
	for i in range(trajectory_points.size()):
		var t = float(i) / float(trajectory_points.size())
		var alpha = t * 0.85
		var col: Color
		if is_compensating:
			col = Color(1.0, 0.2 + t * 0.15, 0.1, alpha)
		else:
			# Rainbow gradient: cyan -> blue -> violet as trail ages
			var hue = 0.52 + t * 0.18
			col = Color.from_hsv(hue, 0.7, 0.95, alpha)
		imm.surface_set_color(col)
		imm.surface_add_vertex(trajectory_points[i])
	imm.surface_end()


func _set_halo_warning(warn: bool) -> void:
	if not halo_mat:
		return
	if warn:
		halo_mat.albedo_color = Color(1.0, 0.2, 0.15, 0.95)
		halo_mat.emission = Color(1.0, 0.2, 0.15)
		halo_mat.emission_energy_multiplier = 2.5
	elif holding_seed or holding_watering_can:
		halo_mat.albedo_color = Color(0.15, 0.95, 0.45, 0.92)
		halo_mat.emission = Color(0.15, 0.95, 0.45)
		halo_mat.emission_energy_multiplier = 2.0
	else:
		halo_mat.albedo_color = Color(0.3, 0.85, 1.0, 0.9)
		halo_mat.emission = Color(0.3, 0.85, 1.0)
		halo_mat.emission_energy_multiplier = 1.8


func _update_halo_pulse(_delta: float) -> void:
	if not halo_mat:
		return
	# Breathing pulse on the halo emission intensity
	var pulse = 1.0 + sin(halo_pulse_time * 3.5) * 0.35
	var base_energy = 1.8
	if is_compensating:
		base_energy = 2.5
		pulse = 1.0 + sin(halo_pulse_time * 8.0) * 0.5  # Fast alarming pulse
	elif holding_seed or holding_watering_can:
		base_energy = 2.0
	halo_mat.emission_energy_multiplier = base_energy * pulse
	# Subtle scale breathing on cursor halo
	var s = 1.0 + sin(halo_pulse_time * 2.8) * 0.05
	cursor_halo.scale = Vector3(s, s, s)


func _update_plant_animation(delta: float) -> void:
	plant_growth_scale = lerpf(plant_growth_scale, target_growth_scale, delta * 3.0)
	stem_container.scale = Vector3.ONE * plant_growth_scale
	drop_marker.visible = holding_seed and is_task_active
	if drop_marker.visible:
		drop_marker.scale = Vector3.ONE * (1.0 + 0.15 * sin(breeze_time * 5.0))

	var target_stem = COLOR_HEALTHY_GREEN if plant_healthy else COLOR_STRESSED_TAN
	var target_leaf = COLOR_HEALTHY_LEAF if plant_healthy else COLOR_STRESSED_LEAF
	stem_mat.albedo_color = stem_mat.albedo_color.lerp(target_stem, delta * 4.0)
	leaf_mat.albedo_color = leaf_mat.albedo_color.lerp(target_leaf, delta * 4.0)

	if plant_growth_scale > 0.05:
		var sway_z = sin(breeze_time * 2.2) * 0.035 * plant_growth_scale
		var sway_x = cos(breeze_time * 1.8) * 0.025 * plant_growth_scale
		stem_container.rotation = Vector3(sway_z, 0, sway_x)


func _process_easy_level_3d(delta: float) -> void:
	match current_task_index:
		0: # Dial Soil in 3D
			var dist = hand_cursor.position.distance_to(pot_center)
			if dist < 0.28 and movement_speed > 0.08:
				dial_progress += delta * 0.45
				var active_count = int(dial_progress * soil_mounds_container.get_child_count())
				for i in range(soil_mounds_container.get_child_count()):
					soil_mounds_container.get_child(i).visible = (i <= active_count)
				if dial_progress >= 1.0:
					_complete_current_repetition()

		1: # Pick seeds to sow in 3D
			var seed_pos = seed_station.global_position
			if not holding_seed:
				if hand_cursor.global_position.distance_to(seed_pos) < 0.18:
					holding_seed = true
					seed_station.visible = false
					held_seed_node.visible = true
					_show_encouragement("Seed in hand. Carry it to the pot.")
			else:
				if hand_cursor.global_position.distance_to(pot_center) < 0.24:
					holding_seed = false
					held_seed_node.visible = false
					for s in planted_seeds_container.get_children():
						if not s.visible:
							s.visible = true
							break
					_show_encouragement("Seed planted.")
					_complete_current_repetition()

		2: # Water the potting in 3D
			var can_pos = watering_can_station.global_position
			if not holding_watering_can:
				if hand_cursor.global_position.distance_to(can_pos) < 0.20:
					holding_watering_can = true
					watering_can_station.visible = false
					_set_active_tool(ToolMode.WATERING_CAN)
					_show_encouragement("Can lifted. Hold it over the pot to pour.")
			else:
				var dist = hand_cursor.global_position.distance_to(pot_center + Vector3(0.08, 0.15, 0))
				if dist < 0.26:
					is_pouring = true
					watering_can_node.rotation_degrees = Vector3(-35, 0, 0)
					water_poured_amount += delta * 0.50
					soil_mat.albedo_color = Color(0.32, 0.22, 0.14).lerp(Color(0.18, 0.11, 0.06), water_poured_amount)
					if randf() < 0.40:
						_spawn_water_droplet()
					if water_poured_amount >= 1.0:
						is_pouring = false
						watering_can_node.rotation_degrees = Vector3.ZERO
						target_growth_scale = 0.55
						_complete_current_repetition()
				else:
					is_pouring = false
					watering_can_node.rotation_degrees = Vector3.ZERO


func _spawn_water_droplet() -> void:
	var d = MeshInstance3D.new()
	var sp = SphereMesh.new()
	var size = randf_range(0.008, 0.018)
	sp.radius = size
	sp.height = size * 1.4
	d.mesh = sp
	var mat = StandardMaterial3D.new()
	mat.albedo_color = Color(0.3, 0.75, 1.0, 0.8)
	mat.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	mat.emission_enabled = true
	mat.emission = Color(0.2, 0.6, 1.0)
	mat.emission_energy_multiplier = 0.5
	d.material_override = mat
	d.position = hand_cursor.global_position + Vector3(randf_range(-0.08, 0.02), 0.08, randf_range(-0.08, 0.02))
	d.top_level = true
	dynamic_3d_container.add_child(d)
	active_droplets.append({"node": d, "vel": Vector3(randf_range(-0.06, 0.06), randf_range(-0.6, -0.85), randf_range(-0.06, 0.06)), "life": randf_range(0.35, 0.6)})


func _update_droplets(delta: float) -> void:
	for i in range(active_droplets.size() - 1, -1, -1):
		var drop = active_droplets[i]
		drop["life"] -= delta
		var node: MeshInstance3D = drop["node"]
		node.position += drop["vel"] * delta
		if drop["life"] <= 0.0:
			node.queue_free()
			active_droplets.remove_at(i)


func _process_multitarget_level_3d(_delta: float) -> void:
	# IMU tilt / mouse only drive 2 DOF (lateral + forward), so hit-test on the table plane.
	var hand_xz = Vector2(hand_cursor.global_position.x, hand_cursor.global_position.z)
	for i in range(active_targets.size() - 1, -1, -1):
		var target = active_targets[i]
		if hand_xz.distance_to(Vector2(target.global_position.x, target.global_position.z)) < 0.16:
			active_targets.remove_at(i)
			target.queue_free()
			_show_encouragement("Reached. Good arm extension.")
	if active_targets.is_empty():
		_complete_current_repetition()


func _report_rep_to_server(record: Dictionary) -> void:
	# Fire and forget: the game must keep working when the server is not running.
	var http := HTTPRequest.new()
	add_child(http)
	http.request_completed.connect(_on_rep_reported.bind(http, record))
	var payload := {
		"device_id": IMU_DEVICE_ID,
		"level": record["stage"],
		"task": record["task"],
		"rep": record["repetition"],
		"duration_s": clampf(record["duration_sec"], 0.01, 600.0),  # server: 0 < duration_s <= 600 (idle time can exceed it)
		"reps_required": required_reps,
	}
	if record["mode"] == "load":  # stored by the server (rep count + peak force), no IMU scoring or level decision
		payload["mode"] = "load"
		payload["peak_load_kg"] = maxf(record["peak_force"], 0.0)
	var body := JSON.stringify(payload)
	if http.request(server_event_url, ["Content-Type: application/json"], HTTPClient.METHOD_POST, body) != OK:
		http.queue_free()


func _on_rep_reported(_result: int, code: int, _headers: PackedStringArray, reply: PackedByteArray, http: HTTPRequest, record: Dictionary) -> void:
	if code == 200:
		if record["mode"] != "load":  # load cell reps get no level decision from the server
			_apply_server_feedback(JSON.parse_string(reply.get_string_from_utf8()), record)
	elif code == 401 or code == 409:
		push_warning("[game_event] server returned %d: no active session" % code)
		_show_encouragement("Session not active: start a session in the portal.")
	else:  # e.g. 404 unknown device (game and wristband device ids differ), 422, or server down (code 0)
		push_warning("[game_event] server returned %d: rep not scored" % code)
	http.queue_free()


func _level_decision_text(short: bool) -> String:
	# Explains, for the player, the server's choice of next level from the level score (average of the scored reps).
	var target: int = next_stage_hint if next_stage_hint > 0 else current_stage % 9 + 1
	if last_level_quality == null or not rule_adapt:
		return "Moving on to level %d." % target
	var score: int = int(roundf(float(last_level_quality)))
	var rules: String = "%d or more moves up, below %d moves down." % [rule_q_up, rule_q_down]
	var basis: String = "the average of your %d scored reps" % level_scored_reps
	if score >= rule_q_up:
		var up_text: String = "back to level 1" if current_stage == 9 else "up to level %d" % target
		if short:
			return "Level score %d. Moving %s." % [score, up_text]
		return "Level score %d, %s. %s Great control, so you move %s." % [score, basis, rules, up_text]
	if score < rule_q_down:
		if current_stage == 1:
			if short:
				return "Level score %d. Staying on level 1." % score
			return "Level score %d, %s. %s Level 1 is the easiest, so you stay here and try again." % [score, basis, rules]
		if short:
			return "Level score %d. Going back to level %d." % [score, target]
		return "Level score %d, %s. %s Your movement was less steady than usual, so you go back to level %d." % [score, basis, rules, target]
	if short:
		return "Level score %d. Repeating level %d (%d+ to move up)." % [score, current_stage, rule_q_up]
	return "Level score %d, %s. %s You are between the two, so you repeat level %d." % [score, basis, rules, current_stage]


func _apply_server_feedback(fb, record: Dictionary) -> void:
	# fb = server reply to the rep event: {"quality": int|null, "level_quality": float|null, "next_level": 1..9|null, ...}
	if not fb is Dictionary:
		return
	record["quality"] = fb.get("quality")  # null for the first rep of a task (nothing to compare with)
	record["level_quality"] = fb.get("level_quality")
	if record.get("run") != level_run:
		return  # reply for a run the player already left (replay, menu, level key): don't steer the new run
	if summary_dialog.visible:  # reply came after the 1.2 s summary delay: redraw with quality + level decision
		call_deferred("_show_level_summary")
	if fb.get("next_level") != null:  # this was the level's last rep: the server has decided where to go
		next_stage_hint = clampi(int(fb["next_level"]), 1, 9)
		last_level_quality = fb.get("level_quality")
		level_scored_reps = int(fb.get("scored_reps", 0))
		rule_q_up = int(fb.get("q_up", rule_q_up))
		rule_q_down = int(fb.get("q_down", rule_q_down))
		rule_adapt = bool(fb.get("adapt", true))
		# Last rep of the level: say how it went and why the next level is what it is.
		var own = "Movement quality %d. " % int(fb["quality"]) if fb.get("quality") != null else ""
		_show_encouragement(own + _level_decision_text(true))
		return
	if fb.get("quality") != null:
		_show_encouragement("Movement quality %d." % int(fb["quality"]))
	else:
		_show_encouragement("Reference rep recorded.")


func _complete_current_repetition() -> void:
	task_completed = true
	is_task_active = false

	var duration = (Time.get_ticks_msec() - rep_start_time_msec) / 1000.0
	var mean_spd = 0.0
	var peak_spd = 0.0
	if not rep_speed_samples.is_empty():
		var total_s = 0.0
		for s in rep_speed_samples:
			total_s += s
			if s > peak_spd:
				peak_spd = s
		mean_spd = total_s / float(rep_speed_samples.size())
	var smoothness = clampf(mean_spd / maxf(1.0, peak_spd), 0.0, 1.0) * 100.0

	# Paper: seedling turns tan on compensatory posture OR "on and off" (jerky) operation.
	var rep_healthy = rep_posture_errors == 0 and (game_mode == "load" or smoothness >= SMOOTHNESS_HEALTHY_MIN)
	plant_healthy = rep_healthy

	var record = {
		"level": int(current_level),
		"stage": current_stage,
		"repetition": current_rep,
		"task": task_name_label.text,
		"duration_sec": duration,
		"path_length": rep_path_length,
		"mean_speed": mean_spd,
		"peak_speed": peak_spd,
		"smoothness_pct": smoothness,
		"posture_errors": rep_posture_errors,
		"plant_health": "Healthy (Fresh Green)" if rep_healthy else "Compensated (Tan)",
		"mode": game_mode,
		"run": level_run,
	}
	if game_mode == "load":
		record["peak_force"] = peak_force
	session_records.append(record)
	_report_rep_to_server(record)  # also buzzes the wristband; load cell reps are stored without IMU scoring (mode "load")

	_show_encouragement("Repetition done. Well done.", true)

	var run := level_run
	await get_tree().create_timer(1.2).timeout
	if run != level_run:
		return  # player replayed / changed level / opened the menu during the pause

	if current_rep < required_reps:
		current_rep += 1
		start_task()
	elif game_mode == "load":
		_show_load_summary()
	else:
		_show_level_summary()


func _show_load_summary() -> void:
	var lv: Dictionary = LOAD_LEVELS[current_stage - 1]
	var count := 0
	var total_time := 0.0
	var peak_sum := 0.0
	var rows := ""
	for r in session_records.slice(level_records_from):  # this run of the level only
		if r.get("mode") == "load" and r.get("stage") == current_stage:
			count += 1
			total_time += r["duration_sec"]
			peak_sum += r["peak_force"]
			rows += "[cell]%s[/cell][cell]%d[/cell][cell]%.1f s[/cell][cell]%.1f[/cell]" % [r["task"], r["repetition"], r["duration_sec"], r["peak_force"]]
	var n := maxf(1.0, float(count))
	summary_title.text = "Load cell level %d of 3 report" % current_stage
	summary_stats_label.text = "[table=3]" + \
		_metric_cell("%.1f s" % total_time, "Total time, %.1f s per rep" % (total_time / n)) + \
		_metric_cell("%d of %d" % [count, required_reps], "Repetitions") + \
		_metric_cell("%.1f" % (peak_sum / n), "Average peak force") + \
		_metric_cell("%.1f to %.1f" % [lv["lo"], lv["hi"]], "Target force band") + \
		_metric_cell("%.0f s" % lv["hold"], "Hold per rep") + \
		"[/table]"
	var head = "[color=#A7B5A2]"
	summary_tasks_breakdown.text = "[table=4][cell]%sTask[/color][/cell][cell]%sRep[/color][/cell][cell]%sTime[/color][/cell][cell]%sPeak force[/color][/cell]" % [head, head, head, head] + rows + "[/table]"
	summary_assessment_label.text = "Force readings are in load cell units (kg once calibrated). Bands are placeholders, not clinical values."
	continue_button.text = "Back to level 1" if current_stage == 3 else "Next level"
	summary_dialog.modulate.a = 0.0
	summary_dialog.show()
	continue_button.grab_focus()
	create_tween().tween_property(summary_dialog, "modulate:a", 1.0, 0.3).set_ease(Tween.EASE_OUT)


func _show_level_summary() -> void:
	var total_time = 0.0
	var total_errors = 0
	var total_path = 0.0
	var count = 0
	var avg_smoothness = 0.0
	var task_breakdown_str = ""

	for r in session_records.slice(level_records_from):  # this run of the level only
		if r.get("stage") == current_stage and r.get("mode", "normal") == "normal":
			count += 1
			total_time += r["duration_sec"]
			total_errors += r["posture_errors"]
			total_path += r["path_length"]
			avg_smoothness += r["smoothness_pct"]
			var qtxt = "-" if r.get("quality") == null else str(int(r["quality"]))
			task_breakdown_str += "[cell]%s[/cell][cell]%d[/cell][cell]%.1f s[/cell][cell]%.2f m[/cell][cell]%d[/cell][cell]%s[/cell]" % [
				r["task"], r["repetition"], r["duration_sec"], r["path_length"], r["posture_errors"], qtxt
			]

	if count > 0:
		avg_smoothness /= float(count)

	var plant_status = "Healthy green" if total_errors <= 1 else "Stressed tan"
	var level_name = "Easy" if current_level == DifficultyLevel.LEVEL_1_EASY else ("Medium" if current_level == DifficultyLevel.LEVEL_2_MEDIUM else "Difficult")

	summary_title.text = "Level %d of 9 report, %s" % [current_stage, level_name.to_lower()]

	summary_stats_label.text = "[table=3]" + \
		_metric_cell("%.1f s" % total_time, "Total time, %.1f s per rep" % (total_time / maxf(1.0, float(count)))) + \
		_metric_cell("%d of %d" % [count, required_reps], "Repetitions") + \
		_metric_cell("%.0f%%" % avg_smoothness, "Smoothness") + \
		_metric_cell("%.2f m" % total_path, "Hand path length") + \
		_metric_cell(str(total_errors), "Posture alerts") + \
		_metric_cell(plant_status, "Plant feedback") + \
		"[/table]"

	var head = "[color=#A7B5A2]"
	summary_tasks_breakdown.text = "[table=6][cell]%sTask[/color][/cell][cell]%sRep[/color][/cell][cell]%sTime[/color][/cell][cell]%sPath[/color][/cell][cell]%sAlerts[/color][/cell][cell]%sQuality[/color][/cell]" % [head, head, head, head, head, head] + \
		task_breakdown_str + "[/table]"

	if total_errors == 0:
		summary_assessment_label.text = "Steady trunk throughout. Elbow extension and shoulder flexion were performed without forward leaning."
	elif total_errors <= 2:
		summary_assessment_label.text = "Good effort with minor trunk substitution. Smoothness and reach path stayed steady."
	else:
		summary_assessment_label.text = "Frequent forward trunk lean. Suggest checking backrest support so reaching comes from the arm."

	var target_stage: int = next_stage_hint if next_stage_hint > 0 else current_stage % 9 + 1
	if target_stage == current_stage:
		continue_button.text = "Repeat level %d" % target_stage
	elif target_stage < current_stage and not (current_stage == 9 and target_stage == 1):
		continue_button.text = "Go back to level %d" % target_stage
	else:
		continue_button.text = "Back to level 1" if current_stage == 9 else "Next level"
	if last_level_quality != null:
		summary_assessment_label.text += "\n\n" + _level_decision_text(false)
	if summary_dialog.visible:
		return  # redraw for a late server reply: contents updated, no second fade-in
	summary_dialog.modulate.a = 0.0
	summary_dialog.show()
	continue_button.grab_focus()
	create_tween().tween_property(summary_dialog, "modulate:a", 1.0, 0.3).set_ease(Tween.EASE_OUT)


func _metric_cell(value: String, caption: String) -> String:
	return "[cell][font_size=24][b]%s[/b][/font_size]\n[color=#A7B5A2][font_size=13]%s[/font_size][/color][/cell]" % [value, caption]


func _on_summary_continue_pressed() -> void:
	summary_dialog.hide()
	if game_mode == "load":
		show_level_intro(current_stage % 3 + 1)
		return
	show_level_intro(next_stage_hint if next_stage_hint > 0 else current_stage % 9 + 1)


func _on_summary_replay_pressed() -> void:
	summary_dialog.hide()
	show_level_intro(current_stage)


func _on_export_data_pressed() -> void:
	var path = "user://stroke_rehab_session_%d.json" % int(Time.get_unix_time_from_system())
	var file = FileAccess.open(path, FileAccess.WRITE)
	if file:
		var export_data = {
			"timestamp": Time.get_datetime_string_from_system(),
			"level": int(current_level),
			"records": session_records
		}
		file.store_string(JSON.stringify(export_data, "\t"))
		file.close()
		_show_encouragement("Session data saved to " + ProjectSettings.globalize_path(path))


func _update_imu_status_ui() -> void:
	var mode_name = ""
	match control_mode:
		ControlMode.HYBRID_AUTO:
			mode_name = "Auto"
		ControlMode.IMU_ONLY:
			mode_name = "IMU"
		ControlMode.MOUSE_ONLY:
			mode_name = "Mouse"
		ControlMode.KEYBOARD_ONLY:
			mode_name = "Keyboard"

	imu_mode_button.text = "Input: %s" % mode_name
	var status = ("● IMU connected, port %d" if imu_connected else "○ Waiting for IMU on port %d") % UDP_PORT
	if imu_status_label.text != status:
		imu_status_label.text = status
		imu_status_label.add_theme_color_override("font_color", Color("9AD48C") if imu_connected else Color("A7B5A2"))


func _show_encouragement(text: String, _celebration: bool = false) -> void:
	if _toast_tween:
		_toast_tween.kill()
	encouragement_label.text = text
	encouragement_banner.size = Vector2.ZERO  # shrink to fit the new text
	var view = get_viewport().get_visible_rect().size
	var toast_y = view.y - 150.0  # bottom centre, above the IMU / hotkey row
	encouragement_banner.position = Vector2((view.x - encouragement_banner.size.x) / 2.0, toast_y + 10.0)
	encouragement_banner.modulate.a = 0.0
	encouragement_banner.show()
	_toast_tween = create_tween().set_parallel(true)
	_toast_tween.tween_property(encouragement_banner, "modulate:a", 1.0, 0.2).set_ease(Tween.EASE_OUT)
	_toast_tween.tween_property(encouragement_banner, "position:y", toast_y, 0.3).set_trans(Tween.TRANS_CUBIC).set_ease(Tween.EASE_OUT)
	_toast_tween.chain().tween_interval(1.6)
	_toast_tween.chain().tween_property(encouragement_banner, "modulate:a", 0.0, 0.4)
	_toast_tween.chain().tween_callback(encouragement_banner.hide)


func _clear_dynamic_objects() -> void:
	seed_station.visible = false
	watering_can_station.visible = false
	for child in dynamic_3d_container.get_children():
		child.queue_free()
	active_targets.clear()


func _spawn_3d_weeds() -> void:
	# Spread wide apart, avoid center (X=0), all positive Z for camera visibility
	var offsets = [Vector3(-0.45, 0.10, 0.25), Vector3(0.15, 0.10, 0.35), Vector3(0.50, 0.10, 0.20)]
	var weed_colors = [Color(0.3, 0.7, 0.15), Color(0.25, 0.6, 0.12), Color(0.35, 0.65, 0.2)]
	for idx in range(offsets.size()):
		var weed = MeshInstance3D.new()
		var prism = PrismMesh.new()
		prism.size = Vector3(0.06, 0.16, 0.035)
		weed.mesh = prism
		var mat = StandardMaterial3D.new()
		mat.albedo_color = weed_colors[idx]
		mat.emission_enabled = true
		mat.emission = weed_colors[idx] * 0.3
		mat.emission_energy_multiplier = 0.4
		weed.material_override = mat
		weed.position = pot_center + offsets[idx]
		dynamic_3d_container.add_child(weed)
		active_targets.append(weed)


func _spawn_3d_bugs() -> void:
	# Spread wide apart, avoid center, all positive Z
	var offsets = [Vector3(-0.40, 0.22, 0.20), Vector3(0.15, 0.30, 0.30), Vector3(0.45, 0.24, 0.15)]
	for off in offsets:
		var bug = MeshInstance3D.new()
		var sphere = SphereMesh.new()
		sphere.radius = 0.028
		sphere.height = 0.038
		bug.mesh = sphere
		var mat = StandardMaterial3D.new()
		mat.albedo_color = Color(0.95, 0.15, 0.1)
		mat.emission_enabled = true
		mat.emission = Color(0.9, 0.1, 0.05)
		mat.emission_energy_multiplier = 0.6
		bug.material_override = mat
		bug.position = pot_center + off
		dynamic_3d_container.add_child(bug)
		active_targets.append(bug)


func _spawn_3d_sunlight() -> void:
	# Spread wide apart, avoid center, all positive Z
	var positions = [Vector3(-0.50, 0.75, 0.20), Vector3(0.15, 0.85, 0.25), Vector3(0.55, 0.75, 0.20)]
	for pos in positions:
		var sun = MeshInstance3D.new()
		var sphere = SphereMesh.new()
		sphere.radius = 0.05
		sphere.height = 0.065
		sun.mesh = sphere
		var mat = StandardMaterial3D.new()
		mat.albedo_color = Color(1.0, 0.9, 0.3)
		mat.emission_enabled = true
		mat.emission = Color(1.0, 0.85, 0.2)
		mat.emission_energy_multiplier = 1.5
		sun.material_override = mat
		sun.position = pos
		dynamic_3d_container.add_child(sun)
		active_targets.append(sun)


func _spawn_3d_wind() -> void:
	# Spread wide apart, avoid center, all positive Z
	var positions = [Vector3(-0.50, 0.65, 0.20), Vector3(0.15, 0.72, 0.30), Vector3(0.55, 0.65, 0.20)]
	for pos in positions:
		var gust = MeshInstance3D.new()
		var cyl = CylinderMesh.new()
		cyl.top_radius = 0.035
		cyl.bottom_radius = 0.035
		cyl.height = 0.2
		gust.mesh = cyl
		var mat = StandardMaterial3D.new()
		mat.albedo_color = Color(0.65, 0.88, 1.0, 0.6)
		mat.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
		mat.emission_enabled = true
		mat.emission = Color(0.5, 0.8, 1.0)
		mat.emission_energy_multiplier = 0.5
		gust.material_override = mat
		gust.position = pos
		gust.rotation_degrees = Vector3(0, 0, 90)
		dynamic_3d_container.add_child(gust)
		active_targets.append(gust)


func _spawn_3d_lightning() -> void:
	# Spread wide apart, avoid center, all positive Z
	var positions = [Vector3(-0.45, 0.78, 0.18), Vector3(0.45, 0.78, 0.18)]
	for pos in positions:
		var bolt = MeshInstance3D.new()
		var prism = PrismMesh.new()
		prism.size = Vector3(0.055, 0.2, 0.025)
		bolt.mesh = prism
		var mat = StandardMaterial3D.new()
		mat.albedo_color = Color(1.0, 0.95, 0.2)
		mat.emission_enabled = true
		mat.emission = Color(1.0, 0.9, 0.15)
		mat.emission_energy_multiplier = 2.0
		bolt.material_override = mat
		bolt.position = pos
		dynamic_3d_container.add_child(bolt)
		active_targets.append(bolt)
