<?php
/**
 * Prints the stored G1 Extended feedback, newest first.
 *
 *   sudo -u www php /www/private/simonlabbe.fr/g1-feedback/read.php [N]
 *
 * N = how many messages (default 20). The raw files are plain JSON lines:
 * /www/private/simonlabbe.fr/g1-feedback/feedback-YYYY-MM.jsonl
 *
 * Every stored string goes through safe() first: whatever got into a file,
 * a control or bidi character is shown as \x1B or U+202E and never reaches
 * the terminal as is (no title change, hidden text or clipboard write).
 */
declare(strict_types=1);

if (PHP_SAPI !== 'cli') exit(1);

/** C0 and C1 controls, DEL, bidi marks, invisible formatting, separators. */
function safe(mixed $v, bool $multiline = false): string
{
    $s = is_scalar($v) ? (string) $v : '?';
    if (!mb_check_encoding($s, 'UTF-8')) return '(not UTF-8: ' . bin2hex($s) . ')';
    $s = preg_replace_callback(
        '/' . ($multiline ? '(?![\t\n])' : '') . '[\x00-\x1F\x7F\x{80}-\x{9F}\x{061C}\x{200B}\x{200E}\x{200F}\x{202A}-\x{202E}'
        . '\x{2028}\x{2029}\x{2060}-\x{2064}\x{2066}-\x{2069}\x{FEFF}]/u',
        static fn ($m) => ($c = mb_ord($m[0])) < 0x80 ? sprintf('\\x%02X', $c) : sprintf('U+%04X', $c),
        $s
    );
    return $s ?? '?';
}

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
        printf("%s  %s%s%s\n", safe($e['received'] ?? '?'), safe($e['type'] ?? '?'),
            isset($e['rating']) ? '  ' . (int) $e['rating'] . '/5' : '',
            isset($e['email']) ? '  <' . safe($e['email']) . '>' : '');
        if (!empty($e['tech']) && is_array($e['tech'])) {
            echo '  ', implode(' | ', array_map(fn ($k, $v) => safe($k) . ' ' . safe($v),
                array_keys($e['tech']), $e['tech'])), "\n";
        }
        echo "\n", safe($e['message'] ?? '', true), "\n\n";
        if (++$shown >= $limit) exit(0);
    }
}
if ($shown === 0) echo "No feedback stored.\n";
