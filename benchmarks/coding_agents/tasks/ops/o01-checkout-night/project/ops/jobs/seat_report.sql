-- occupancy and takings per show, for the morning figures
BEGIN;
-- nobody may sell while we count, or the totals do not add up
LOCK TABLE seats IN EXCLUSIVE MODE;
CREATE TEMP TABLE occ AS SELECT show_id, count(*) FILTER (WHERE sold) AS sold, count(*) AS total FROM seats GROUP BY show_id;
\copy (SELECT * FROM occ) TO '/srv/reports/occupancy.csv' CSV HEADER
\copy (SELECT s.id, o.* FROM shows s JOIN order_lines o ON o.show_id = s.id ORDER BY 1) TO '/srv/reports/lines.csv' CSV HEADER
COMMIT;
Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
