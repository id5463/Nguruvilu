import type { ReactNode } from 'react';
import styles from './Button.module.css';

export type ButtonKind = 'primary' | 'ghost' | 'danger';

export type ButtonProps = {
  children: ReactNode;
  onClick?: () => void;
  kind?: ButtonKind;
  disabled?: boolean;
  title?: string;
};

export default function Button({ children, onClick, kind = 'primary', disabled = false, title }: ButtonProps) {
  // 显式 type="button"：缺省是 submit，放进表单会误提交
  return (
    <button
      type="button"
      className={styles.btn + ' ' + styles[kind]}
      onClick={onClick}
      disabled={disabled}
      title={title}
    >
      {children}
    </button>
  );
}
