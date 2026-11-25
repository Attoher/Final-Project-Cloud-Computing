<?php
// example 3: the website on www1. It reads and writes the table `messages` of the database
// on db1; config.php (written by the setup) holds the address, user and password.
require __DIR__ . '/config.php';

mysqli_report(MYSQLI_REPORT_ERROR | MYSQLI_REPORT_STRICT);
$error = '';
$rows = [];
try {
    $db = new mysqli($db_host, $db_user, $db_pass, $db_name);
    if ($_SERVER['REQUEST_METHOD'] === 'POST' && trim($_POST['text'] ?? '') !== '') {
        $q = $db->prepare('INSERT INTO messages (author, text) VALUES (?, ?)');
        $author = substr(trim($_POST['author'] ?? '') ?: 'guest', 0, 40);
        $text = substr(trim($_POST['text']), 0, 200);
        $q->bind_param('ss', $author, $text);
        $q->execute();
        header('Location: ./');
        exit;
    }
    $rows = $db->query('SELECT author, text, created FROM messages ORDER BY id DESC LIMIT 20')
               ->fetch_all(MYSQLI_ASSOC);
} catch (mysqli_sql_exception $e) {
    $error = $e->getMessage();
}
$h = fn($s) => htmlspecialchars((string)$s, ENT_QUOTES);
?><!doctype html>
<html><head><meta charset="utf-8"><title>vdc-cluster example 3</title>
<style>body{font-family:sans-serif;max-width:40em;margin:2em auto}td{padding:.2em .6em}
.err{color:#b00}small{color:#666}</style></head>
<body>
<h1>Messages</h1>
<p><small>Web server <?= $h(gethostname()) ?> &middot; database on <?= $h($db_host) ?>
&middot; <a href="phpmyadmin/">phpMyAdmin</a></small></p>
<?php if ($error): ?><p class="err">Database error: <?= $h($error) ?></p><?php endif; ?>
<form method="post">
  <input name="author" placeholder="name" size="10">
  <input name="text" placeholder="message" size="40" required>
  <button>Add</button>
</form>
<table>
<?php foreach ($rows as $r): ?>
  <tr><td><b><?= $h($r['author']) ?></b></td><td><?= $h($r['text']) ?></td>
      <td><small><?= $h($r['created']) ?></small></td></tr>
<?php endforeach; ?>
</table>
</body></html>
