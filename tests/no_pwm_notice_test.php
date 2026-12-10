<?php
// The settings page hint for a machine where no PWM controller is found.
$sourceRoot = __DIR__ . '/../src/usr/local/emhttp/plugins/fanctrlplus2';
require_once "$sourceRoot/include/Common.php";

$failures = [];
$check = function ($condition, string $message) use (&$failures) {
    if (!$condition) $failures[] = $message;
};
$root = sys_get_temp_dir() . '/fcp_no_pwm_notice_' . getmypid();
$installed = "$root/dynamix.system.temp";
mkdir($installed, 0777, true);

$pwm = [['chip' => 'nct6798', 'name' => 'pwm1', 'sensor' => '/sys/devices/platform/nct6775.656/hwmon/hwmon3/pwm1']];
$check(fcp_no_pwm_notice($pwm, $installed) === '', 'With a controller found there is nothing to explain.');

$hint = fcp_no_pwm_notice([], $installed);
$check(str_contains($hint, 'No PWM controllers found.'), 'The hint must say what is wrong.');
$check(str_contains($hint, 'its driver is probably not loaded'), 'The hint must name the likely cause.');
$check(str_contains($hint, '<a href="/Settings/TempSettings">Settings → System Temp</a>'), 'With System Temp installed, the hint must link to its page.');
$check(preg_match('#<li>Note the drivers <strong>Available drivers</strong>.*?</li><li><strong>Detect</strong>.*?Available drivers.*?</li><li>Check <strong>Available drivers</strong>.*?</li><li><strong>Save</strong>.*?</li><li><strong>Load drivers</strong>#s', $hint) === 1, 'The hint must give the steps in the order of that page: note the list, Detect, Available drivers, Save, Load drivers.');
// Detect replaces the field and Save replaces drivers.conf (System Temp's
// TempSettings.page: detectModules() sets the field, save_modules() writes
// the file), so a driver typed in by hand is lost unless it is added back.
$check(str_contains($hint, 'Detect replaces that list, and Save replaces the saved one'), 'The hint must warn that Detect and Save replace the driver lists.');
$check(str_contains($hint, 'add back any noted driver that Detect left out and that you still need'), 'The hint must say to keep the drivers still needed before saving.');
// That page shows Unload drivers instead of Load drivers when every saved
// module is already loaded.
$check(str_contains($hint, 'If the button reads <strong>Unload drivers</strong> instead, every saved driver is already loaded'), 'The hint must say what the Unload drivers button means.');
$readme = file_get_contents(__DIR__ . '/../README.md');
$check(str_contains($readme, 'first note the drivers already listed') && str_contains($readme, 'Unload drivers'), 'The README must give the same steps as the notice.');
$check(substr_count($hint, ' ex. ') >= 2, 'The steps must carry examples of what to expect.');
$check(str_contains($hint, 'Saving alone does not load them'), 'The hint must say why Load drivers is needed after Save.');
$check(!str_contains($hint, 'Install <strong>Dynamix System Temperature</strong>'), 'An installed plugin must not be offered for installation.');

$check(str_contains($hint, 'If Detect finds no fan chip'), 'The hint must say what to do when the chip has no built-in driver, with an example.');

$missing = fcp_no_pwm_notice([], "$root/absent");
$check(str_contains($missing, 'Install <strong>Dynamix System Temperature</strong> from Apps first'), 'Without System Temp, the hint must say to install it first.');
$check(!str_contains($missing, '<a href='), 'A link to a page that does not exist must not be offered.');

$page = file_get_contents("$sourceRoot/fanctrlplus2.page");
$check(str_contains($page, '<?= fcp_no_pwm_notice($pwms) ?>'), 'The settings page must show the hint for the controllers it lists.');

exec('rm -rf ' . escapeshellarg($root));

if ($failures) {
    fwrite(STDERR, implode("\n", $failures) . "\n");
    exit(1);
}

echo "no PWM notice tests passed\n";
