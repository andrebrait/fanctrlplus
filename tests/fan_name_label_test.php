<?php
// The name field of a fan block reads "Fan name" everywhere, and its tooltip
// says what a block is.
$sourceRoot = __DIR__ . '/../src/usr/local/emhttp/plugins/fanctrlplus2';
$failures = [];
$check = function ($condition, string $message) use (&$failures) {
    if (!$condition) $failures[] = $message;
};

$render = file_get_contents("$sourceRoot/include/FanBlockRender.php");
$check(preg_match('/<td class="fcp-help-cursor"\s+title="[^"]*">\s*Fan name\s*<\/td>/', $render) === 1, 'The name field must read "Fan name".');
$check(str_contains($render, 'One block drives one fan header (PWM channel)'), 'The name tooltip must say what a block is.');

$page = file_get_contents("$sourceRoot/fanctrlplus2.page");
$check(str_contains($page, '<strong>Fan name:</strong>') && str_contains($page, 'One block drives one fan header (PWM channel)'), 'The help text must describe the Fan name field and what a block is.');
foreach (['fanctrlplus2.page', 'include/FanBlockRender.php', 'include/update.fanctrlplus2.php'] as $file) {
    $check(!str_contains(file_get_contents("$sourceRoot/$file"), 'Custom Name'), "$file must not call the field Custom Name any more.");
}

if ($failures) {
    fwrite(STDERR, implode("\n", $failures) . "\n");
    exit(1);
}
echo "fan name label tests passed\n";
