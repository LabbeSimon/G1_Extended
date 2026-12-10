<?php
/**
 * Prints the stored G1 Extended feedback, newest first.
 *
 *   sudo -u www php /www/private/simonlabbe.fr/g1-feedback/read.php [N]
 *
 * N = how many messages (default 20). The raw files are plain JSON lines:
 * /www/private/simonlabbe.fr/g1-feedback/feedback-YYYY-MM.jsonl
 */
declare(strict_types=1);

if (PHP_SAPI !== 'cli') exit(1);

$limit = max(1, (int) ($argv[1] ?? 20));
$files = glob(__DIR__ . '/feedback-*.jsonl') ?: [];
rsort($files);

$shown = 0;
foreach ($files as $file) {
    $lines = array_reverse(file($file, FILE_IGNORE_NEW_LINES | FILE_SKIP_EMPTY_LINES) ?: []);
    foreach ($lines as $line) {
        $e = json_decode($line, true);
        if (!is_array($e)) continue;
        echo str_repeat('-', 60), "\n";
        printf("%s  %s%s%s\n", $e['received'] ?? '?', $e['type'] ?? '?',
            isset($e['rating']) ? "  {$e['rating']}/5" : '',
            isset($e['email']) ? "  <{$e['email']}>" : '');
        if (!empty($e['tech'])) {
            echo '  ', implode(' | ', array_map(fn ($k, $v) => "$k $v", array_keys($e['tech']), $e['tech'])), "\n";
        }
        echo "\n", $e['message'] ?? '', "\n\n";
        if (++$shown >= $limit) exit(0);
    }
}
if ($shown === 0) echo "No feedback stored.\n";
