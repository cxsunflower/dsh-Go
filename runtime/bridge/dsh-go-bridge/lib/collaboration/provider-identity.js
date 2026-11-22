import { createHash } from 'node:crypto';
import { resolve } from 'node:path';

const pathKey = path => process.platform === 'win32' ? resolve(path).toLowerCase() : resolve(path);
const hash = value => createHash('sha256').update(JSON.stringify(value)).digest('hex');

export function providerIdentity(ctx, agent, profile) {
  return {
    hostId: hash(pathKey(ctx.get('profileContext').dir)),
    profileId: hash([agent, pathKey(profile.root), pathKey(profile.dbDir), profile.project ?? null]),
  };
}
