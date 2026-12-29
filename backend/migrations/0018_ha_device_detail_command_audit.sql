BEGIN;

SET LOCAL search_path = public;

ALTER TABLE ha_command_logs DROP CONSTRAINT ha_command_logs_command_chk;
ALTER TABLE ha_command_logs ADD CONSTRAINT ha_command_logs_command_chk CHECK (
    command IN ('turn_on', 'turn_off', 'toggle', 'set_brightness', 'set_temperature',
                'set_hvac_mode', 'set_fan_mode', 'set_color_temp', 'set_light_color',
                'set_light_effect', 'set_swing_mode', 'volume_up', 'volume_down',
                'volume_mute', 'play', 'pause', 'activate_scene', 'run_script')
);

COMMIT;
