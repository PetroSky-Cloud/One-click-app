<?php
// Render an init template the way the WHMCS Proxmox module does:
// html_entity_decode on template and values, then a plain Smarty "string:" fetch.
// usage: php render.php <path to Smarty.class.php> <template file> <vars.json>
error_reporting(E_ALL & ~E_WARNING & ~E_NOTICE & ~E_DEPRECATED);
require $argv[1];
$template = html_entity_decode(html_entity_decode(file_get_contents($argv[2]), ENT_QUOTES));
$vars = json_decode(file_get_contents($argv[3]), true);
if (!is_array($vars)) { fwrite(STDERR, "bad vars json\n"); exit(2); }
array_walk_recursive($vars, function (&$v) { if (is_string($v)) { $v = html_entity_decode($v); } });
$smarty = new Smarty();
$smarty->setCompileDir(sys_get_temp_dir() . '/oca-smarty-compile');
$smarty->force_compile = 1;
$smarty->caching = 0;
foreach ($vars as $key => $value) { $smarty->assign($key, $value); }
echo $smarty->fetch('string:' . $template, uniqid());
