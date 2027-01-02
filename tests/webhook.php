<?php
# Stand-in for Discord in the smoke test, prints each message it receives
file_put_contents('php://stderr', 'WEBHOOK ' . file_get_contents('php://input') . "\n");
http_response_code(204);
