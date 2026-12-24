'use strict';

// Preloaded only into the nested actions/checkout Node process.
// Turn workflow error commands from a failed attempt into plain log text so a
// successful retry does not leave red annotations in the job summary.
function sanitize(value) {
  return value
    .replace(/::error::/g, '[previous attempt error] ')
    .replace(/##\[error\]/g, '[previous attempt error] ');
}

for (const stream of [process.stdout, process.stderr]) {
  if (!stream || typeof stream.write !== 'function') continue;
  const original = stream.write.bind(stream);
  stream.write = function (...args) {
    try {
      if (typeof args[0] === 'string') {
        args[0] = sanitize(args[0]);
      } else if (Buffer.isBuffer(args[0])) {
        args[0] = Buffer.from(sanitize(args[0].toString('utf8')), 'utf8');
      }
    } catch (err) {
      // Never let logging cleanup affect checkout behavior.
    }
    return original(...args);
  };
}
