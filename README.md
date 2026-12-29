# Flower shop manager

Website for running the shop: customer ordering, sales, members and points, invoices, GST, costs and reports.

- Customers: the main page
- Staff and managers: the same address ending in `#staff`

## Files
- `index.html`: the app (no build step)
- `cloud.js`: connects the app to Supabase. The two values in it are public by design.
- `supabase/setup.sql`: database, access rules and customer functions. Run it in the Supabase SQL Editor; it is safe to run again.
- `photos/`: ready-made menu photos, with sources in `photos/CREDITS.md`
- `splash/`: opening animation and the home page picture, both made for this shop
- `vendor/supabase.js`: supabase-js 2.121.0 (MIT licence)

Never put a Supabase secret or service_role key in this repository.
