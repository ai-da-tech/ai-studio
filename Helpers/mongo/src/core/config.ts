import type { ReadPreferenceMode } from 'mongodb';

/** The extension's settings, fixed here; AI Studio passes what it changes with each request. */
export interface CompassConfig {
  defaultLimit: number;
  maxTimeMS: number;
  schemaSampleSize: number;
  readPreference: ReadPreferenceMode;
  connectionTimeoutMS: number;
  hideSystemDatabases: boolean;
  showSystemCollections: boolean;
}

export function getConfig(): CompassConfig {
  return {
    defaultLimit: 20,
    maxTimeMS: 60000,
    schemaSampleSize: 1000,
    readPreference: 'primary',
    connectionTimeoutMS: 30000,
    hideSystemDatabases: false,
    showSystemCollections: true
  };
}
