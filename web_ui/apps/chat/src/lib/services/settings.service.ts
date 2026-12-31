import {
	API_KEY_SESSIONSTORAGE_KEY,
	CONFIG_LOCALSTORAGE_KEY,
	USER_OVERRIDES_LOCALSTORAGE_KEY
} from '#lib/constants/index.ts';
import { browser } from '$app/env';

// ZInC: the API key lives for this tab only, unless "Remember on this device" is on
const TAB_KEY = 'zinc.apiKey';

export class SettingsService {
	static loadConfig(): {
		config: Record<string, unknown>;
		userOverrides: string[];
		isFirstVisit: boolean;
	} {
		if (!browser) {
			return { config: {}, isFirstVisit: false, userOverrides: [] };
		}
		try {
			const storedConfigRaw = localStorage.getItem(CONFIG_LOCALSTORAGE_KEY);
			const isFirstVisit = storedConfigRaw === null;
			const config = JSON.parse(storedConfigRaw || '{}') as Record<string, unknown>;
			if ('apiKey' in config) {
				// an older version kept the API key in localStorage: move it to this tab, once
				const legacyKey = config.apiKey;
				if (!sessionStorage.getItem(API_KEY_SESSIONSTORAGE_KEY) && typeof legacyKey === 'string') {
					sessionStorage.setItem(API_KEY_SESSIONSTORAGE_KEY, legacyKey);
				}
				delete config.apiKey;
				localStorage.setItem(CONFIG_LOCALSTORAGE_KEY, JSON.stringify(config));
			}
			const apiKey = sessionStorage.getItem(API_KEY_SESSIONSTORAGE_KEY);
			if (apiKey !== null) config.apiKey = apiKey;
			const userOverrides = JSON.parse(
				localStorage.getItem(USER_OVERRIDES_LOCALSTORAGE_KEY) || '[]'
			) as string[];
			if (config.apiKey && config.apiKeyRemember === undefined) {
				// saved by an earlier page: it stays, so the update locks nobody out
				config.apiKeyRemember = true;
			} else if (config.apiKeyRemember !== true) {
				const tab = sessionStorage.getItem(TAB_KEY);
				if (tab) config.apiKey = tab;
				else delete config.apiKey;
			}
			return { config, isFirstVisit, userOverrides };
		} catch (error) {
			console.warn('Failed to parse config from localStorage, using defaults:', error);
			return { config: {}, isFirstVisit: false, userOverrides: [] };
		}
	}

	static migrateLegacyTheme(): string | null {
		if (!browser) return null;
		const legacyTheme = localStorage.getItem('theme');
		if (legacyTheme) {
			localStorage.removeItem('theme');
			return legacyTheme;
		}
		return null;
	}

	static saveConfig(config: Record<string, unknown>, userOverrides: string[]): void {
		if (!browser) return;
		try {
			const keep = config.apiKeyRemember === true;
			const { apiKey, ...rest } = config;
			if (typeof apiKey === 'string' && apiKey && !keep) sessionStorage.setItem(TAB_KEY, apiKey);
			else sessionStorage.removeItem(TAB_KEY);
			// the legacy session slot must not resurrect a key this save keeps only on disk, or none at all
			sessionStorage.removeItem(API_KEY_SESSIONSTORAGE_KEY);
			localStorage.setItem(CONFIG_LOCALSTORAGE_KEY, JSON.stringify(keep ? config : rest));
			localStorage.setItem(USER_OVERRIDES_LOCALSTORAGE_KEY, JSON.stringify(userOverrides));
		} catch (error) {
			console.error('Failed to save config to localStorage:', error);
		}
	}
}
