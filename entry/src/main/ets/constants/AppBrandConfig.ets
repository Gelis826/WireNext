/**
 * WireNext brand, version, legal, and MIIT ICP filing constants (single source of truth).
 *
 * Note: APP_ICP_FILING_NO stays empty until MIIT filing is approved.
 * When empty, the About sheet hides the filing row completely (no placeholder text).
 * When populated, it renders automatically and opens MIIT_BEIAN_URL on tap.
 */
export const APP_NAME: string = 'WireNext';
export const BUNDLE_NAME: string = 'dev.gelis.wglink';
export const APP_VERSION_NAME: string = '1.2.0';
export const APP_BUILD_LABEL: string = '20270102';
export const APP_VERSION_DISPLAY: string = `V ${APP_VERSION_NAME} (Build ${APP_BUILD_LABEL})`;
export const APP_LICENSE_NAME: string = 'MIT License';

export const DEVELOPER_NAME: string = 'Gelis.xu';
export const SUPPORT_EMAIL: string = '806938079@qq.com';

export const REPO_NAME: string = 'Gelis826/WireNext';
export const REPO_URL: string = 'https://github.com/Gelis826/WireNext';
export const ISSUES_URL: string = 'https://github.com/Gelis826/WireNext/issues';

/** Public HTTPS legal page URLs (for AGC submission & optional reference) */
export const PRIVACY_POLICY_URL: string = 'https://gelis826.github.io/WireNext/privacy-policy.html';
export const USER_AGREEMENT_URL: string = 'https://gelis826.github.io/WireNext/user-agreement.html';
export const OPEN_SOURCE_URL: string = 'https://gelis826.github.io/WireNext/open-source-licenses.html';

/** MIIT APP ICP filing number reservation (hidden while empty) */
export const APP_ICP_FILING_NO: string = '';
export const MIIT_BEIAN_URL: string = 'https://beian.miit.gov.cn';

/** Privacy Policy & User Agreement versioning */
export const PRIVACY_POLICY_VERSION: string = '1.0';
export const LEGAL_EFFECTIVE_DATE: string = '2027-01-02';
