export interface OhosApplicationIdentity {
  readonly name: string;
}

export function resolveOhosBundleName(applicationInfo: OhosApplicationIdentity): string {
  const name = applicationInfo.name;
  if (name.trim().length === 0) {
    throw new Error('The running application bundle name is unavailable');
  }
  return name;
}
