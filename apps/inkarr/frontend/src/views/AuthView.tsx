import { BookOpen } from 'lucide-react';
import { ArrAuthView } from '@uniseerr/arr-ui';
import { api, ApiError } from '../api/client';
import type { AuthStatus } from '../api/types';

export function AuthView({
  mode,
  onAuthenticated,
}: {
  mode: 'setup' | 'login';
  onAuthenticated: (status: AuthStatus) => void;
}) {
  return (
    <ArrAuthView
      appName="Inkarr"
      libraryNoun="manga"
      AppIcon={BookOpen}
      mode={mode}
      onSubmitSetup={(credentials) => api.setup(credentials)}
      onSubmitLogin={(credentials) => api.login(credentials)}
      onAuthenticated={onAuthenticated}
      formatError={(caught) => (caught instanceof ApiError ? caught.message : 'Authentication failed.')}
    />
  );
}
