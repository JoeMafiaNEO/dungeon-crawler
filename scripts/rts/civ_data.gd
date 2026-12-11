class_name CivData
extends Resource
## Civilization bonuses tied to player class.
## Warriors -> Iron Vanguard (infantry swarm), Rogues -> Shadow Covenant (speed/raids),
## Mages -> Arcane Dominion (fast ages, elite late-game).
## Issue #297 (RTS F5, spec §5): the Architect civ replaces the old
## bonusless fall-through; every civ carries 1 unique unit (replacing
## its base production slot, ruled §9.6), 2 unique techs (researched
## in the unique building) and 1 unique building. In standalone
## Warlord the civ is pick-derived; Warlord's Domain stays
## class-mapped through for_class exactly as before.

@export var civ_id: String = ""
@export var display_name: String = ""
@export var color: Color = Color.WHITE
@export var description: String = ""
## Issue #297: one-line playstyle for the selection screen.
@export var playstyle: String = ""

# Multipliers (1.0 = no bonus).
@export var spearman_hp_mult: float = 1.0
@export var spearman_dmg_mult: float = 1.0
@export var archer_dmg_mult: float = 1.0
@export var archer_range_mult: float = 1.0
@export var knight_dmg_mult: float = 1.0
@export var knight_hp_mult: float = 1.0
@export var train_time_mult: float = 1.0
@export var move_speed_mult: float = 1.0
@export var gather_rate_mult: float = 1.0
@export var age_cost_mult: float = 1.0
@export var townhall_hp_mult: float = 1.0
# Issue #297: Architect economy identity (1.0 for the other civs).
@export var building_cost_mult: float = 1.0
@export var build_speed_mult: float = 1.0
@export var tower_dmg_mult: float = 1.0
@export var siege_dmg_mult: float = 1.0

# Unique unit names (flavor; same AI as base types).
@export var spearman_name: String = "Spearman"
@export var archer_name: String = "Archer"
@export var knight_name: String = "Knight"

# Starting resources bonus.
@export var start_wood: int = 0
@export var start_food: int = 0
@export var start_gold: int = 0
@export var start_stone: int = 0

## Issue #297: the four civs, in selection-screen order.
const ALL_CIV_IDS: Array[String] = [
	"iron_vanguard", "shadow_covenant", "arcane_dominion", "architect"]

## Issue #297: unique unit per civ (real types, civ-gated in
## RTSBuilding.queue_unit; each replaces its base slot).
const UNIQUE_UNITS := {
	"iron_vanguard": "legionary",
	"shadow_covenant": "ranger",
	"arcane_dominion": "spellblade",
	"architect": "golem_engineer",
}
## The base production slot each unique replaces (ruled §9.6).
const REPLACED_SLOTS := {
	"iron_vanguard": "spearman",
	"shadow_covenant": "archer",
	"arcane_dominion": "knight",
	"architect": "spearman",
}
## Issue #298 (F6, ruled §9.7): civ-doubled menu types —
## a second gated type per civ (Architect's is F5's
## golem_engineer, already in UNIQUE_UNITS; Engineer is the
## universal support type). Same queue_unit gate.
const DOUBLED_UNITS := {
	"berserker": "shadow_covenant",
	"battle_mage": "arcane_dominion",
}
## Issue #297: unique building per civ (civ-gated build-menu entry;
## hosts the civ's techs, ruled §9.6).
const UNIQUE_BUILDINGS := {
	"iron_vanguard": "bastion",
	"shadow_covenant": "hideout",
	"arcane_dominion": "spire",
	"architect": "guild_hall",
}
## Issue #305 F1: one farm type per civ (civ-gated build-menu
## entry; the farm is the second per-civ building identity).
const FARM_BUILDINGS := {
	"iron_vanguard": "legion_fields",
	"shadow_covenant": "bloodroot_hollow",
	"arcane_dominion": "aether_orchard",
	"architect": "granary_engine",
}
## Issue #297: the minimal research vocabulary — 2 techs per civ,
## one-time faction purchases researched in the unique building.
## Costs/times are tuning data (Jesse's to reshape).
const TECHS := {
	"drill_yards": {"civ": "iron_vanguard", "name": "Drill Yards",
		"desc": "Units train 20% faster.",
		"cost": {"wood": 150, "food": 100, "gold": 0, "stone": 0},
		"time": 30.0},
	"fortified_halls": {"civ": "iron_vanguard", "name": "Fortified Halls",
		"desc": "Buildings gain +25% max HP.",
		"cost": {"wood": 0, "food": 0, "gold": 50, "stone": 200},
		"time": 40.0},
	"night_roads": {"civ": "shadow_covenant", "name": "Night Roads",
		"desc": "Units move 15% faster.",
		"cost": {"wood": 100, "food": 100, "gold": 0, "stone": 0},
		"time": 30.0},
	"poisoned_tips": {"civ": "shadow_covenant", "name": "Poisoned Tips",
		"desc": "Archers and Rangers poison their targets.",
		"cost": {"wood": 50, "food": 0, "gold": 150, "stone": 0},
		"time": 40.0},
	"ley_lines": {"civ": "arcane_dominion", "name": "Ley Lines",
		"desc": "Villagers gather 25% faster.",
		"cost": {"wood": 100, "food": 0, "gold": 100, "stone": 0},
		"time": 30.0},
	"aether_forges": {"civ": "arcane_dominion", "name": "Aether Forges",
		"desc": "Knights and Spellblades deal +20% damage.",
		"cost": {"wood": 0, "food": 100, "gold": 200, "stone": 0},
		"time": 40.0},
	"master_masons": {"civ": "architect", "name": "Master Masons",
		"desc": "Construction is 50% faster.",
		"cost": {"wood": 100, "food": 0, "gold": 0, "stone": 100},
		"time": 30.0},
	"siegeworks": {"civ": "architect", "name": "Siegeworks",
		"desc": "Siege, Golems and towers deal +30% damage.",
		"cost": {"wood": 150, "food": 0, "gold": 100, "stone": 100},
		"time": 40.0},
}


static func unique_unit_for(civ_id: String) -> String:
	return str(UNIQUE_UNITS.get(civ_id, ""))


static func unique_building_for(civ_id: String) -> String:
	return str(UNIQUE_BUILDINGS.get(civ_id, ""))


## Issue #305 F1: the farm type for a civ ("" when unknown).
static func farm_building_for(civ_id: String) -> String:
	return str(FARM_BUILDINGS.get(civ_id, ""))


## Issue #305 F2: true when the type is one of the four farms.
static func is_farm_type(type_id: String) -> bool:
	return FARM_BUILDINGS.values().has(type_id)


static func replaced_slot_for(civ_id: String) -> String:
	return str(REPLACED_SLOTS.get(civ_id, ""))


## The civ that owns a unique unit/building type ("" when the type
## is not civ-unique). The single gate lookup for queue_unit and
## construction.
static func unique_owner(type_id: String) -> String:
	for civ_id in UNIQUE_UNITS:
		if UNIQUE_UNITS[civ_id] == type_id:
			return civ_id
	for civ_id in UNIQUE_BUILDINGS:
		if UNIQUE_BUILDINGS[civ_id] == type_id:
			return civ_id
	for civ_id in FARM_BUILDINGS:
		if FARM_BUILDINGS[civ_id] == type_id:
			return civ_id
	if DOUBLED_UNITS.has(type_id):
		return str(DOUBLED_UNITS[type_id])
	return ""


static func tech_ids_for(civ_id: String) -> Array:
	var out: Array = []
	for tech_id in TECHS:
		if str(TECHS[tech_id].get("civ", "")) == civ_id:
			out.append(tech_id)
	return out


static func tech_def(tech_id: String) -> Dictionary:
	return TECHS.get(tech_id, {})


## Display names for the F5 types (HUD buttons, selection screen).
static func type_display_name(type_id: String) -> String:
	match type_id:
		"legionary":
			return "Legionary"
		"ranger":
			return "Ranger"
		"spellblade":
			return "Spellblade"
		"golem_engineer":
			return "Golem-Engineer"
		"bastion":
			return "Bastion"
		"hideout":
			return "Hideout"
		"spire":
			return "Spire"
		"guild_hall":
			return "Guild Hall"
		"legion_fields":
			return "Legion Fields"
		"bloodroot_hollow":
			return "Bloodroot Hollow"
		"aether_orchard":
			return "Aether Orchard"
		"granary_engine":
			return "Granary Engine"
		"javelin_thrower":
			return "Javelin Thrower"
		"scout_cavalry":
			return "Scout Cavalry"
		"standard_bearer":
			return "Standard Bearer"
		"siege_tower":
			return "Siege Tower"
		"transport_ship":
			return "Transport Ship"
		"fire_ship":
			return "Fire Ship"
		"war_hound":
			return "War Hound"
		"battle_mage":
			return "Battle Mage"
	return type_id.replace("_", " ").capitalize()


static func for_class(class_id: String) -> CivData:
	var civ := CivData.new()
	match class_id:
		"warrior":
			civ.civ_id = "iron_vanguard"
			civ.display_name = "Iron Vanguard"
			civ.color = Color(0.8, 0.2, 0.2)
			civ.description = "Heavy infantry swarm. Outlast them."
			civ.playstyle = "Shield-wall Legionaries hold the line while Bastions anchor the front."
			civ.spearman_hp_mult = RTSTuning.get_civ_mult("iron_vanguard", "spearman_hp_mult", 1.3)
			civ.spearman_dmg_mult = RTSTuning.get_civ_mult("iron_vanguard", "spearman_dmg_mult", 1.15)
			civ.train_time_mult = RTSTuning.get_civ_mult("iron_vanguard", "train_time_mult", 0.8)
			civ.townhall_hp_mult = RTSTuning.get_civ_mult("iron_vanguard", "townhall_hp_mult", 1.5)
			civ.spearman_name = "Legionary"
		"rogue":
			civ.civ_id = "shadow_covenant"
			civ.display_name = "Shadow Covenant"
			civ.color = Color(0.5, 0.2, 0.8)
			civ.description = "Fast raiders. Strike where they aren't."
			civ.playstyle = "Stealthed Rangers raid from Hideouts; speed is armor."
			civ.archer_dmg_mult = RTSTuning.get_civ_mult("shadow_covenant", "archer_dmg_mult", 1.25)
			civ.archer_range_mult = RTSTuning.get_civ_mult("shadow_covenant", "archer_range_mult", 1.1)
			civ.move_speed_mult = RTSTuning.get_civ_mult("shadow_covenant", "move_speed_mult", 1.15)
			civ.gather_rate_mult = RTSTuning.get_civ_mult("shadow_covenant", "gather_rate_mult", 1.1)
			civ.archer_name = "Ranger"
		"mage":
			civ.civ_id = "arcane_dominion"
			civ.display_name = "Arcane Dominion"
			civ.color = Color(0.2, 0.4, 0.9)
			civ.description = "Race through the ages. Hit Empire first."
			civ.playstyle = "Cheap ages into Spellblades; Spires convert from range."
			civ.age_cost_mult = RTSTuning.get_civ_mult("arcane_dominion", "age_cost_mult", 0.7)
			civ.knight_dmg_mult = RTSTuning.get_civ_mult("arcane_dominion", "knight_dmg_mult", 1.3)
			civ.knight_hp_mult = RTSTuning.get_civ_mult("arcane_dominion", "knight_hp_mult", 1.15)
			civ.knight_name = "Spellblade"
			civ.start_wood = RTSTuning.get_civ_int("arcane_dominion", "start_wood", 100)
			civ.start_food = RTSTuning.get_civ_int("arcane_dominion", "start_food", 100)
			civ.start_gold = RTSTuning.get_civ_int("arcane_dominion", "start_gold", 100)
		_:
			# Issue #297: the Architect civ replaces the old bonusless
			# Iron-Vanguard fall-through (spec §1.5/§5) — builder/
			# economy identity: cheaper buildings, faster
			# construction, stronger towers, siege identity.
			civ.civ_id = "architect"
			civ.display_name = "Architects' Guild"
			civ.color = Color(0.85, 0.6, 0.2)
			civ.description = "Build faster. Build stronger. Let the walls fight."
			civ.playstyle = "Cheap, fast construction behind Golem-Engineers and Guild Halls."
			civ.building_cost_mult = RTSTuning.get_civ_mult("architect", "building_cost_mult", 0.8)
			civ.build_speed_mult = RTSTuning.get_civ_mult("architect", "build_speed_mult", 1.5)
			civ.tower_dmg_mult = RTSTuning.get_civ_mult("architect", "tower_dmg_mult", 1.3)
			civ.siege_dmg_mult = RTSTuning.get_civ_mult("architect", "siege_dmg_mult", 1.25)
			civ.start_stone = RTSTuning.get_civ_int("architect", "start_stone", 100)
	return civ


static func for_civ_id(civ_id: String) -> CivData:
	match civ_id:
		"iron_vanguard":
			return for_class("warrior")
		"shadow_covenant":
			return for_class("rogue")
		"arcane_dominion":
			return for_class("mage")
		"architect":
			return for_class("architect")
	return for_class("warrior")
