const fs = require('node:fs');
const path = require('node:path');

// Local runs have no build-info.json, so /version reports a clearly fake
// commit instead of pretending to know one. In Lambda the file is present in
// the package root because scripts/build.sh writes it into dist/.
const fallback = {
  commit: process.env.GIT_COMMIT || 'dev',
  ref: 'local',
  runId: 'local',
  builtAt: null,
  source: 'unbuilt'
};

let info = fallback;
const file = path.join(__dirname, '..', 'build-info.json');

if (fs.existsSync(file)) {
  try {
    info = { ...fallback, ...JSON.parse(fs.readFileSync(file, 'utf8')), source: 'build' };
  } catch {
    info = { ...fallback, source: 'unreadable' };
  }
}

module.exports = info;
