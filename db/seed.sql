-- Placeholder catalog. Replace titles/artists/covers with your own parodies.
-- cover_key = filename stem of web/covers/<cover_key>.png (falls back to a generated pixel sleeve).
-- 12 records, 4 genres x 3 records, 6 artists x 2 records, each with 4 pressings = 48 shop items.

insert into records (cover_key, title, artist, release_year, genre, base_value) values
  ('rec01', 'Sample Record 01', 'Sample Artist A', 1969, 'jazz',    150),
  ('rec02', 'Sample Record 02', 'Sample Artist A', 1971, 'jazz',    220),
  ('rec03', 'Sample Record 03', 'Sample Artist B', 1975, 'jazz',    310),
  ('rec04', 'Sample Record 04', 'Sample Artist B', 1977, 'rock',    180),
  ('rec05', 'Sample Record 05', 'Sample Artist C', 1980, 'rock',    260),
  ('rec06', 'Sample Record 06', 'Sample Artist C', 1983, 'rock',    340),
  ('rec07', 'Sample Record 07', 'Sample Artist D', 1986, 'funk',    140),
  ('rec08', 'Sample Record 08', 'Sample Artist D', 1988, 'funk',    200),
  ('rec09', 'Sample Record 09', 'Sample Artist E', 1991, 'funk',    280),
  ('rec10', 'Sample Record 10', 'Sample Artist E', 1994, 'ambient', 120),
  ('rec11', 'Sample Record 11', 'Sample Artist F', 1997, 'ambient', 240),
  ('rec12', 'Sample Record 12', 'Sample Artist F', 2001, 'ambient', 400)
on conflict (cover_key) do nothing;

insert into pressings (record_id, variant, rarity, value_mult)
select r.id, v.variant, v.rarity::rarity_tier, v.mult
from records r
cross join (values
  ('reissue',     'common',   1.0),
  ('colored',     'uncommon', 1.5),
  ('first_press', 'rare',     2.5),
  ('misprint',    'grail',    5.0)
) as v(variant, rarity, mult)
on conflict (record_id, variant) do nothing;

insert into goals (name, rule, bonus)
select * from (values
  ('Jazz Head',      '{"type":"genre_count","genre":"jazz","n":3}'::jsonb,    400),
  ('Rock Lifer',     '{"type":"genre_count","genre":"rock","n":3}'::jsonb,    400),
  ('Funk Brother',   '{"type":"genre_count","genre":"funk","n":3}'::jsonb,    400),
  ('Ambient Drifter','{"type":"genre_count","genre":"ambient","n":3}'::jsonb, 400),
  ('Artist A Fan',   '{"type":"artist_count","artist":"Sample Artist A","n":3}'::jsonb, 500),
  ('Artist E Fan',   '{"type":"artist_count","artist":"Sample Artist E","n":3}'::jsonb, 500)
) as g(name, rule, bonus)
where not exists (select 1 from goals);
