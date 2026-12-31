import {
	API_KEY_SESSIONSTORAGE_KEY,
	CONFIG_LOCALSTORAGE_KEY,
	USER_OVERRIDES_LOCALSTORAGE_KEY
} from '#lib/constants/index.ts';
import { browser } from '$app/env';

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
			const { apiKey, ...stored } = config;
			if (typeof apiKey === 'string' && apiKey) {
				sessionStorage.setItem(API_KEY_SESSIONSTORAGE_KEY, apiKey);
			} else {
				sessionStorage.removeItem(API_KEY_SESSIONSTORAGE_KEY);
			}
			localStorage.setItem(CONFIG_LOCALSTORAGE_KEY, JSON.stringify(stored));
			localStorage.setItem(USER_OVERRIDES_LOCALSTORAGE_KEY, JSON.stringify(userOverrides));
		} catch (error) {
			console.error('Failed to save config to localStorage:', error);
		}
	}
}
