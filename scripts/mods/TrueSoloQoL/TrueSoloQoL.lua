local mod = get_mod("TrueSoloQoL")
local PlayerMovement = require("scripts/utilities/player_movement")

-- Required, never read off _G. All three are modules and have never been
-- globals, so `rawget(_G, ...)` returns nil and every test below would silently
-- answer "no" with nothing in the log to say so.
local MatchmakingConstants = require("scripts/settings/network/matchmaking_constants")
local MultiplayerSessionManager = require("scripts/managers/multiplayer/multiplayer_session_manager")
local PresenceSettings = require("scripts/settings/presence/presence_settings")

local HOST_TYPES = MatchmakingConstants.HOST_TYPES

mod:hook("PlayerUnitSpawnManager", "_num_available_bot_slots", function(func, ...)
	if mod:get("disable_bots") then
		return 0
	end
	return func(...)
end)

function mod.toggle_pause()
	if Managers.state.game_session:is_server() then
		local time = Managers.time
		local timer = "gameplay"

		if time:local_scale(timer) == 0 then
			time:set_local_scale(timer, 1)
		else
			time:set_local_scale(timer, 0)
		end
	end
end

mod:command("pause", mod:localize("toggle_pause"), function()
	mod.toggle_pause()
end)

function mod.restart_level()
	local mechanism_manager = Managers.mechanism

	local mechanism_name = mechanism_manager:mechanism_name()
	local mission_context = mechanism_manager._mechanism._context

	mechanism_manager:change_mechanism(mechanism_name, mission_context)
	mechanism_manager:trigger_event("all_players_ready")
end

mod:command("restart", mod:localize("restart_level"), mod.restart_level)

mod:hook_safe("GameModeCoopCompleteObjective", "init", function(self)
	self._settings.mission_end_grace_time_disabled = 3
	self._settings.mission_end_grace_time_dead = 3
end)

mod:hook("GameModeCoopCompleteObjective", "evaluate_end_conditions", function(func, self, ...)
	if mod:get("auto_restart") then
		local t = Managers.time:time("gameplay")
		local failure_conditions_met = self:_failure_conditions_met()
		if self._is_server and failure_conditions_met and self._end_t ~= nil and self._end_t < t then
			mod.restart_level()
			return false
		end
	end
	return func(self, ...)
end)

mod:hook("CinematicSceneSystem", "_can_play", function(func, self, cinematic_name, ...)
	if cinematic_name == "intro_abc" and mod:get("skip_cutscene") then
		return false
	end
	return func(self, cinematic_name, ...)
end)

local function position_at_cursor(local_player)
	local viewport_name = local_player.viewport_name

	local camera_position = Managers.state.camera:camera_position(viewport_name)
	local camera_rotation = Managers.state.camera:camera_rotation(viewport_name)
	local camera_direction = Quaternion.forward(camera_rotation)

	local range = 500

	local world = Managers.world:world("level_world")
	local physics_world = World.get_data(world, "physics_world")

	local new_position
	local result = PhysicsWorld.immediate_raycast(
		physics_world,
		camera_position,
		camera_direction,
		range,
		"all",
		"types",
		"statics",
		"collision_filter",
		"filter_player_character_shooting_raycast_statics"
	)

	if result then
		local num_hits = #result

		for i = 1, num_hits, 1 do
			local hit = result[i]
			local hit_actor = hit[4]
			local hit_unit = Actor.unit(hit_actor)
			local player_unit = local_player.player_unit
			local ray_hit_self = player_unit and (hit_unit == player_unit)

			if not ray_hit_self then
				new_position = hit[1]
				break
			end
		end
	end

	return new_position
end

function mod.teleport_to_cursor()
	local player = Managers.player:local_player(1)
	local unit = player.player_unit
	local position = position_at_cursor(player)
	if position then
		PlayerMovement.teleport_fixed_update(unit, position)
	end
end

-- Game modes that count as "a run". A solo session is not automatically a
-- mission -- the hub, the Psykhanium, the shooting range and the prologue are
-- all singleplay sessions too, and none of them should be reported as the
-- Mourningstar (the Psykhanium already reports itself honestly).
local MISSION_GAME_MODES = {
	coop_complete_objective = true,
	expedition = true,
	survival = true,
}

local function is_singleplay()
	local session_manager = Managers.multiplayer_session
	if not session_manager then
		return false
	end

	local ok, host_type = pcall(session_manager.host_type, session_manager)
	if not ok or not host_type then
		return false
	end

	-- The literal is a fallback, not the primary test: HOST_TYPES is a
	-- table.enum so its values are their own names, and a future rename of the
	-- constant then degrades instead of silently disabling both features.
	return host_type == HOST_TYPES.singleplay or host_type == "singleplay"
end

local function in_solo_mission()
	if not is_singleplay() then
		return false
	end

	local game_mode_manager = Managers.state and Managers.state.game_mode
	if not game_mode_manager then
		return false
	end

	local ok, game_mode_name = pcall(game_mode_manager.game_mode_name, game_mode_manager)

	return ok and game_mode_name ~= nil and MISSION_GAME_MODES[game_mode_name] == true
end

-- Leaving a mission should not also leave the strike team; the escape menu has
-- its own Leave Party button for that.
--
-- The decision is not made in the button, it is made from the reason string in
-- mechanism_left_session.lua:23 -- "leave_mission" calls _leave_party(),
-- "leave_mission_stay_in_party" does nothing. So the whole fix is rewriting one
-- argument. The reason is not invented here: mechanism_adventure and
-- mechanism_expedition both use it themselves, and
-- MultiplayerSessionManager._rpc_ignore_slot_reservation treats the two
-- identically, so slot reservation is unaffected.
--
-- Must be mod:hook, not mod:hook_safe -- hook_safe runs after the original and
-- cannot change its arguments. If a future feature needs this method too, it
-- has to go inside this hook: a second hook on the same method from the same
-- mod is logged as a rehook and silently dropped.
local KEEP_PARTY_REASON = "leave_mission_stay_in_party"

local function should_keep_party(reason)
	if reason ~= "leave_mission" then
		return false
	end

	if not mod:get("keep_strike_team") then
		return false
	end

	-- Solo sessions only, and the host type is the whole test: a singleplay
	-- session cannot contain anyone else, so this can never hold a player in a
	-- strike team full of randoms. Leaving a matchmade mission keeps dropping
	-- the party exactly as it does in vanilla.
	return is_singleplay()
end

mod:hook(MultiplayerSessionManager, "leave", function (func, self, reason)
	if should_keep_party(reason) then
		-- Info level, so a player's log says whether this fired without them
		-- having to enable anything. No line means the scoping said no.
		mod:info("leaving the mission but staying in the strike team")

		reason = KEEP_PARTY_REASON
	end

	return func(self, reason)
end)

-- Report the Mourningstar while soloing a mission.
--
-- Presence is derived from the session's host type, not from the level:
-- evaluate_presence maps HOST_TYPES.singleplay to "onboarding" or
-- "training_grounds", so a solo run advertises itself to friends and to the
-- strike team as the Psykhanium. Rewriting the verdict here rather than at
-- presence_name reaches everything downstream at once -- the HUD and social
-- presence text, the party's own checks, and the activity id the presence
-- manager syncs to the backend.
--
-- "onboarding" is also worth intercepting for a second reason: its presence
-- settings carry split_party = true, so SocialService._check_split_party drops
-- the party outright for anyone who has not finished the onboarding narrative.
local advertising_hub = false

mod:hook(PresenceSettings, "evaluate_presence", function (func, game_state)
	local activity_id = func(game_state)

	-- Only the two verdicts a singleplay session can produce are candidates;
	-- anything else (a real mission, end of round, loading, the menus) is left
	-- exactly as the game decided it.
	local rewrite = mod:get("advertise_hub_presence")
		and (activity_id == "training_grounds" or activity_id == "onboarding")
		and in_solo_mission()

	if not rewrite then
		advertising_hub = false

		return activity_id
	end

	if not advertising_hub then
		advertising_hub = true

		mod:info("advertising presence as the Mourningstar for this solo mission")
	end

	return "hub"
end)
