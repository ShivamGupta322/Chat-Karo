// Named places (ADR-031): the labels rooms get instead of a bare area code. EDIT THE LIST BELOW for your city.
// Runs automatically on first start of an empty mongo volume, after init-indexes.js. After an edit, re-run it:
//   MSYS_NO_PATHCONV=1 docker compose exec -T mongo mongosh --quiet chaterl /docker-entrypoint-initdb.d/seed-places.js
// Re-running is safe: entries are matched by `id`, and seeded places no longer listed are removed.
//
// radiusM is how prominent the place is: when a cell holds several, the largest one names the room.
// Coordinates are public points of interest, never a user's position.

const PLACES = [
  // Demo: the dev picker's test spots A and B (made-up names).
  { id: "demo-library", name: "Central Library", kind: "library", lat: 57.6491, lng: 10.4074, radiusM: 80 },
  { id: "demo-food-court", name: "Food Court", kind: "food", lat: 57.6491, lng: 10.4088, radiusM: 40 },

  // London, around test spot C.
  { id: "london-charing-cross", name: "Charing Cross", kind: "station", lat: 51.5074, lng: -0.1280, radiusM: 120 },
  { id: "london-trafalgar-square", name: "Trafalgar Square", kind: "square", lat: 51.5081, lng: -0.1281, radiusM: 130 },
  { id: "london-leicester-square", name: "Leicester Square", kind: "square", lat: 51.5105, lng: -0.1303, radiusM: 100 },
  { id: "london-covent-garden", name: "Covent Garden", kind: "market", lat: 51.5118, lng: -0.1240, radiusM: 200 },
  { id: "london-piccadilly-circus", name: "Piccadilly Circus", kind: "square", lat: 51.5101, lng: -0.1340, radiusM: 110 },
  { id: "london-british-museum", name: "British Museum", kind: "museum", lat: 51.5194, lng: -0.1270, radiusM: 150 },
  { id: "london-st-jamess-park", name: "St James's Park", kind: "park", lat: 51.5025, lng: -0.1349, radiusM: 400 },
  { id: "london-eye", name: "London Eye", kind: "landmark", lat: 51.5033, lng: -0.1196, radiusM: 90 },
];

// The same encoding as geo_service's geohash.erl, to 7 characters.
function geohash7(lat, lng) {
  const alphabet = "0123456789bcdefghjkmnpqrstuvwxyz";
  const la = [-90, 90];
  const lo = [-180, 180];
  let out = "";
  let bits = 0;
  for (let i = 0; i < 35; i++) {
    const [r, v] = i % 2 === 0 ? [lo, lng] : [la, lat];
    const mid = (r[0] + r[1]) / 2;
    const high = v >= mid;
    r[high ? 0 : 1] = mid;
    bits = bits * 2 + (high ? 1 : 0);
    if (i % 5 === 4) {
      out += alphabet[bits];
      bits = 0;
    }
  }
  return out;
}

const dbName = process.env.MONGO_INITDB_DATABASE || "chaterl";
const places = db.getSiblingDB(dbName).places;

// Check the whole list first, so a typo changes nothing.
const ids = new Set();
for (const p of PLACES) {
  const ok =
    /^[a-z0-9-]{1,60}$/.test(p.id) &&
    !ids.has(p.id) &&
    typeof p.name === "string" &&
    p.name.trim() === p.name &&
    p.name.length >= 1 &&
    p.name.length <= 40 &&
    /^[a-z-]{1,20}$/.test(p.kind) &&
    Math.abs(p.lat) <= 90 &&
    Math.abs(p.lng) <= 180 &&
    p.radiusM > 0;
  if (!ok) throw new Error(`seed-places: bad or duplicate entry: ${JSON.stringify(p)}`);
  ids.add(p.id);
}

for (const p of PLACES) {
  places.replaceOne(
    { _id: p.id },
    {
      seeded: true,
      name: p.name,
      kind: p.kind,
      location: { type: "Point", coordinates: [p.lng, p.lat] },
      geohash: geohash7(p.lat, p.lng),
      radiusM: p.radiusM,
    },
    { upsert: true }
  );
}
const removed = places.deleteMany({ seeded: true, _id: { $nin: [...ids] } }).deletedCount;
print(`chatErl: ${PLACES.length} places seeded, ${removed} removed`);
