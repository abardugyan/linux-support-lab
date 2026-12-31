SELECT json_build_object('open', count(*))
FROM tickets
WHERE status = 'open';
