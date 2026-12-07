class_name DropEntry
extends Resource
## One weighted entry in a mob's drop table.

@export var item: ItemData
@export var weight: float = 1.0
## Issue #284 (procedural items P1): a procedural entry rolls
## a per-instance record on this base item instead of
## dropping the handmade item itself. profile names the
## mob-oriented drop profile (ProcItems.PROFILES). The entry
## rides the same weighted roll and the same filters.
@export var proc: bool = false
@export var profile: String = ""
