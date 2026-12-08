-- Placeholder catalog. Replace titles/artists/covers with your own parodies.
-- cover_key = filename stem of web/covers/<cover_key>.png (falls back to a generated pixel sleeve).
-- 12 records, 4 genres x 3 records, 6 artists x 2 records, each with 4 pressings = 48 shop items.

insert into records (cover_key, title, artist, release_year, genre, base_value) values
  ('rec01', 'blinding fingers', 'weekday', 2020, 'rnb',    150),
  ('rec02', 'beat it slow', 'mike jack offson', 1971, 'pop',    220),
  ('rec03', 'man in the coffin', 'alice in paint', 1975, 'rock',    310),
  ('rec04', 'war bacon', 'white sabbath', 1977, 'rock',    180),
  ('rec05', 'in your room', 'ariel, detergent', 1980, 'shoegaze',    260),
  ('rec06', 'clarify ft.coyote', 'zeee', 2012, 'edm',    340),
  ('rec07', 'december hail', 'bows and lilies', 1986, 'rock',    140),
  ('rec08', 'elliptical', 'mechanical instrument', 1988, 'math rock',    200),
  ('rec09', 'yes pole', 'goon toliver', 2024, 'rap',    280),
  ('rec10', 'heavy machinery license', 'olive oil gomez', 2019, 'soft pop', 120),
  ('rec11', 'csap', 'nostalgic minecraft dude', 2008, 'ambient', 240),
  ('rec12', 'bloodshoot', 'clubs and beats', 2001, 'ambient', 400)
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
