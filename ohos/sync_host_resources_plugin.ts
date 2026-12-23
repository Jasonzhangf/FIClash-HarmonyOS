import fs from 'fs';
import path from 'path';

const sourcePath = path.resolve(__dirname, '../assets/images/icon.png');
const destinations = [
  path.resolve(__dirname, 'AppScope/resources/base/media/app_icon.png'),
  path.resolve(__dirname, 'entry/src/main/resources/base/media/icon.png'),
];

function syncHostResources() {
  if (!fs.existsSync(sourcePath)) {
    throw new Error(`Shared icon does not exist: ${sourcePath}`);
  }
  for (const destination of destinations) {
    fs.mkdirSync(path.dirname(destination), { recursive: true });
    fs.copyFileSync(sourcePath, destination);
  }
}

export function syncHostResourcesPlugin() {
  return {
    pluginId: 'sync-host-resources-plugin',
    apply(rootNode) {
      const runSync = () => {
        syncHostResources();
      };

      runSync();
      rootNode.afterNodeEvaluate(() => {
        runSync();
      });
    },
  };
}
