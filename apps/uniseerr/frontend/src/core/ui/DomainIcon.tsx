import { BookOpen, Film, Headphones, Sparkles, Tv } from 'lucide-react';
import type { MediaDomain } from '../api/types';

export function DomainIcon({
  mediaType,
  className = 'h-8 w-8 text-slate-500',
}: {
  mediaType: MediaDomain;
  className?: string;
}) {
  switch (mediaType) {
    case 'movie':
      return <Film className={className} aria-hidden="true" />;
    case 'tv':
      return <Tv className={className} aria-hidden="true" />;
    case 'anime':
      return <Sparkles className={className} aria-hidden="true" />;
    case 'manga':
      return <BookOpen className={className} aria-hidden="true" />;
    case 'audio':
      return <Headphones className={className} aria-hidden="true" />;
  }
}
