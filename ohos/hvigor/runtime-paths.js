'use strict';

const crypto = require('crypto');
const path = require('path');

function isCI(env) {
  return env.CI !== 'false' && Boolean(
      env.BUILD_ID || env.BUILD_NUMBER || env.CI || env.CI_APP_ID ||
      env.CI_BUILD_ID || env.CI_BUILD_NUMBER || env.CI_NAME ||
      env.CONTINUOUS_INTEGRATION || env.RUN_ID,
  );
}

function getWorkspaceDir(config, engineVersion, cwd, userHome, env) {
  const version = config.hvigorVersion || engineVersion;
  const dependencies = config.dependencies || {};
  const names = Object.getOwnPropertyNames(dependencies);
  const offline = (value) => value.startsWith('file:') || value.endsWith('.tgz');
  const useSpec = !isCI(env) && !offline(version) &&
      !names.some((name) => offline(dependencies[name])) &&
      names.length === 1 && names[0] === '@ohos/hvigor-ohos-plugin' &&
      version > '2.5.0';
  const key = useSpec ? [
    `@ohos/hvigor@${version}`,
    ...names.sort().map((name) => `${name}@${dependencies[name]}`),
  ].join(',') : cwd;
  const hash = crypto.createHash('md5').update(key).digest('hex');
  return path.resolve(userHome, 'project_caches', hash, 'workspace');
}

module.exports = {getWorkspaceDir, isCI};
